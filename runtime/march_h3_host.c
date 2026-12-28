/* runtime/march_h3_host.c — HTTP/3 on the event loop: one UDP socket, the QUIC
 * endpoint on it (march_quic_engine.h) and an HTTP/3 engine for each connection
 * (march_h3_conn.h).  Requests run as the loop's jobs (march_http_mux.h).
 *
 * One loop thread owns all of it, and has no TCP listener: a datagram of a
 * client that changed its address must find the one endpoint that knows the
 * connection, and a loop busy with QUIC must not slow the TCP ones.
 *
 * Linked only into a program that calls HttpServer.http3.  Without MARCH_QUIC
 * (the REPL, a build that keeps the whole stdlib) it is a stub that refuses.  See march_h3_ops.h. */

#ifndef _GNU_SOURCE
#  define _GNU_SOURCE        /* march_quic_sock.h */
#endif

#include "march_h3_ops.h"
#include "march_https.h"

#include <stddef.h>
#include <stdint.h>

#ifndef MARCH_QUIC

#include <stdio.h>
#include <stdlib.h>

void march_http_server_set_http3(int64_t on) {
    if (!on) return;
    fprintf(stderr, "march: HttpServer: this build has no HTTP/3 (http3 needs march --compile)\n");
    exit(1);
}

#else

#include "march_h3_conn.h"
#include "march_http.h"
#include "march_http_internal.h"
#include "march_http_mux.h"
#include "march_quic_engine.h"
#include "march_quic_sock.h"
#include "march_scheduler.h"
#include "march_tls_server.h"

#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define SEC           (1000 * MQ_MS)
#define RX_BATCHES    8              /* received in a turn before the loop does other work */
#define TX_RETRY      MQ_MS          /* the socket is full: look again after this */
#define TX_GIVE_UP    (20 * MQ_MS)   /* still full: a datagram is lost, as on any full link */
#define SEND_GROWTH   (8u << 20)     /* a stream's send buffer: 640 Mbit/s at 100 ms */
#define KEEP_ALIVE    (10 * SEC)     /* below the idle limit of any usual client */
#define SWEEP_APART   (100 * MQ_MS)  /* HTTP/3's own timeouts are seconds: no finer than this */

typedef struct h3c {
    march_mux_t      mux;            /* first: its ops cast back */
    march_h3_host_t *host;
    mq_conn_t       *q;
    march_h3_conn_t *h3;
    struct h3c      *prev, *next;    /* host->conns */
    struct h3c      *todo_next;
    unsigned         todo : 1, kept_alive : 1;
} h3c;

struct march_h3_host {
    march_quic_sock_t so;
    mq_endpoint_t    *ep;
    march_h3_config_t cfg;
    void             *pipeline;
    h3c              *conns;
    h3c              *todo, **todo_tail;    /* connections to look at */
    uint64_t          cert;                 /* the g_cert.gen in use */
    uint64_t          sweep_at, swept;      /* the next and the last look at HTTP/3's timeouts */
    uint64_t          full_since;           /* the socket had no room; 0: it has */
    uint64_t          keep_alive;
    int               stopping;
    march_quic_rx_t   rx;
    march_quic_tx_t   tx;
};

/* ── The certificate ──────────────────────────────────────────────────── */

/* The slot (march_tls_server.c) tells us of each pair it takes, on whatever
 * thread; the loop looks at [gen] every turn. */
static struct {
    pthread_mutex_t  mu;
    SSL_CTX         *ctx;
    _Atomic uint64_t gen;
} g_cert = {.mu = PTHREAD_MUTEX_INITIALIZER};

static int choose_h3(SSL *ssl, const unsigned char **out, unsigned char *outlen,
                     const unsigned char *in, unsigned inlen, void *arg) {
    (void)ssl; (void)arg;
    static const unsigned char h3[] = {2, 'h', '3'};
    return SSL_select_next_proto((unsigned char **)out, outlen, h3, sizeof h3, in, inlen) == OPENSSL_NPN_NEGOTIATED
               ? SSL_TLSEXT_ERR_OK : SSL_TLSEXT_ERR_ALERT_FATAL;
}

static void on_cert(const char *cert, size_t cert_len, const char *key, size_t key_len, void *arg) {
    (void)arg;
    char err[256];
    SSL_CTX *ctx;
    /* Expired is the slot's to judge, and it took it. */
    if (mts_ctx_from_pem(cert, cert_len, key, key_len, 1, &ctx, err, sizeof err) != 0) {
        fprintf(stderr, "march: http3: keeping the old certificate: %s\n", err);
        return;
    }
    SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION);
    SSL_CTX_set_alpn_select_cb(ctx, choose_h3, NULL);
    SSL_CTX_set_client_hello_cb(ctx, mq_client_hello, NULL);
    pthread_mutex_lock(&g_cert.mu);
    SSL_CTX *old = g_cert.ctx;
    g_cert.ctx = ctx;
    atomic_fetch_add(&g_cert.gen, 1);
    pthread_mutex_unlock(&g_cert.mu);
    SSL_CTX_free(old);
}

static void take_cert(march_h3_host_t *h) {
    if (atomic_load(&g_cert.gen) == h->cert) return;
    pthread_mutex_lock(&g_cert.mu);
    mq_endpoint_set_server_ctx(h->ep, g_cert.ctx);
    h->cert = atomic_load(&g_cert.gen);
    pthread_mutex_unlock(&g_cert.mu);
}

/* ── Sending ──────────────────────────────────────────────────────────── */

/* 1: h->tx is empty; 0: the socket is full, and nothing more can be written. */
static int tx_flush(march_h3_host_t *h, uint64_t now) {
    while (march_quic_sock_send(&h->so, &h->tx)) {
        if (!h->full_since) h->full_since = now ? now : 1;
        if (now - h->full_since < TX_GIVE_UP) return 0;
        h->tx.from++;
        h->full_since = now;
    }
    h->full_since = 0;
    h->tx.n = h->tx.from = 0;
    return 1;
}

/* Everything [q] has to send.  0: the socket is full, call again. */
static int send_conn(march_h3_host_t *h, mq_conn_t *q) {
    uint64_t now = march_mono_ns();
    for (;;) {
        if ((h->full_since || h->tx.n == MARCH_QUIC_BATCH) && !tx_flush(h, now)) return 0;
        int i = h->tx.n;
        size_t n = mq_conn_send(q, &h->tx.m[i].path, &h->tx.m[i].ecn, h->tx.buf[i], now);
        if (!n) return 1;
        h->tx.m[i].len = n;
        h->tx.n++;
    }
}

/* ── Connections ──────────────────────────────────────────────────────── */

static void look_at(h3c *c) {
    if (c->todo) return;
    c->todo = 1;
    c->todo_next = NULL;
    *c->host->todo_tail = c;
    c->host->todo_tail = &c->todo_next;
}

static march_h2_request_t *mux_next(march_mux_t *m) { return march_h3_conn_next_request(((h3c *)m)->h3); }
static void mux_respond(march_mux_t *m, uint64_t sid, int status, const march_h2_field_t *f, size_t nf,
                        const uint8_t *body, size_t n, int head_only) {
    march_h3_conn_respond(((h3c *)m)->h3, sid, status, f, nf, body, n, head_only, march_mono_ns());
}
static void mux_reset(march_mux_t *m, uint64_t sid) { march_h3_conn_reset(((h3c *)m)->h3, sid, march_mono_ns()); }
static int  mux_gone(const march_mux_t *m) {
    uint64_t code; const char *why;
    return mq_conn_closed(((const h3c *)m)->q, &code, &why) != MQ_OPEN;
}
static void mux_back(march_mux_t *m, int evfd) { (void)evfd; look_at((h3c *)m); }
static const march_mux_ops_t mux_ops = {mux_next, mux_respond, mux_reset, mux_gone, mux_back};

static void conn_new(march_h3_host_t *h, mq_conn_t *q, uint64_t now) {
    h3c *c = calloc(1, sizeof *c);
    if (!c || !(c->h3 = march_h3_conn_new(&h->cfg, q, now))) {
        free(c);
        mq_conn_free(q, now);
        return;
    }
    c->host = h;
    c->q = q;
    c->mux.ops = &mux_ops;
    c->mux.pipeline = h->pipeline;
    mq_path_t p;
    mq_conn_path(q, &p);
    /* No descriptor: the socket is every client's, so no handler may have it. */
    c->mux.sock = march_http_conn_sock(-1, (const struct sockaddr *)&p.remote, 1, MARCH_HTTP_V3);
    c->next = h->conns;
    if (h->conns) h->conns->prev = c;
    h->conns = c;
    mq_conn_set_user(q, c);
    if (h->stopping) march_h3_conn_shutdown(c->h3, now);
    look_at(c);
}

/* Not in the todo list, and no handler has its requests. */
static void conn_free(march_h3_host_t *h, h3c *c, uint64_t now) {
    assert(!c->todo && c->mux.jobs == 0);
    if (c->prev) c->prev->next = c->next; else h->conns = c->next;
    if (c->next) c->next->prev = c->prev;
    march_http_conn_sock_done(c->mux.sock);
    march_h3_conn_free(c->h3);
    mq_conn_free(c->q, now);
    free(c);
}

/* Bring [c] up to date.  0: the socket is full, call again. */
static int service(march_h3_host_t *h, h3c *c) {
    march_h3_conn_run(c->h3, march_mono_ns());
    while (!march_h3_conn_output_full(c->h3) && march_mux_start_job(&c->mux)) {}
    if ((c->mux.jobs > 0) != c->kept_alive) {
        /* Nothing passes while a client waits for a slow handler. */
        c->kept_alive = !c->kept_alive;
        mq_conn_keep_alive(c->q, c->kept_alive ? h->keep_alive : MQ_NEVER);
    }
    uint64_t now = march_mono_ns();
    int over = march_h3_conn_done(c->h3, now) && c->mux.jobs == 0;
    if (!send_conn(h, c->q)) return 0;
    if (over) { conn_free(h, c, now); return 1; }
    uint64_t d = march_h3_conn_deadline(c->h3);
    if (d < h->sweep_at) h->sweep_at = d;
    return 1;
}

/* Something happened to [q].  The host's connections wait until all that
 * arrived is in, and are then looked at once; one that is not ours yet may be
 * gone after the engine's next call. */
static void attend(march_h3_host_t *h, mq_conn_t *q) {
    h3c *c = mq_conn_user(q);
    if (c) look_at(c);
    /* A full socket: a handshake's packets are lost, and sent again. */
    else (void)send_conn(h, q);
}

static void sweep(march_h3_host_t *h, uint64_t now) {
    if (h->sweep_at > now || now - h->swept < SWEEP_APART) return;
    h->swept = now;
    h->sweep_at = MQ_NEVER;
    for (h3c *c = h->conns; c; c = c->next) {
        uint64_t d = march_h3_conn_deadline(c->h3);
        if (d <= now) { march_h3_conn_tick(c->h3, now); look_at(c); }
        else if (d < h->sweep_at) h->sweep_at = d;
    }
}

/* ── The loop's side ──────────────────────────────────────────────────── */

static int h3_turn(march_h3_host_t *h) {
    take_cert(h);
    int full = h->full_since && !tx_flush(h, march_mono_ns());
    int got = 0;
    for (int k = 0; k < RX_BATCHES; k++) {
        got = march_quic_sock_recv(&h->so, &h->rx);
        uint64_t now = march_mono_ns();
        for (int i = 0; i < got; i++) {
            if (h->rx.mm[i].msg_hdr.msg_flags & MSG_TRUNC) continue;
            mq_path_t path;
            uint8_t ecn;
            march_quic_sock_path(&h->so, &h->rx, i, &path, &ecn);
            mq_conn_t *q = mq_feed(h->ep, &path, ecn, h->rx.buf[i], h->rx.mm[i].msg_len, now);
            if (q) attend(h, q);
        }
        if (got < MARCH_QUIC_BATCH) break;
    }
    uint64_t now = march_mono_ns();
    mq_conn_t *q;
    while ((q = mq_accept(h->ep))) conn_new(h, q, now);
    sweep(h, now);
    if (full) return 0;                      /* what arrived is in; the rest would only send */
    while ((q = mq_tick(h->ep, now))) attend(h, q);
    while (h->todo) {
        h3c *c = h->todo;
        h->todo = c->todo_next;
        if (!h->todo) h->todo_tail = &h->todo;
        c->todo = 0;
        if (!service(h, c)) { look_at(c); return 0; }
    }
    for (;;) {
        if (h->tx.n == MARCH_QUIC_BATCH && !tx_flush(h, now)) return 0;
        int i = h->tx.n;
        h->tx.m[i].ecn = 0;
        if (!(h->tx.m[i].len = mq_endpoint_send(h->ep, &h->tx.m[i].path, h->tx.buf[i]))) break;
        h->tx.n++;
    }
    (void)tx_flush(h, now);
    return got == MARCH_QUIC_BATCH;
}

static uint64_t h3_deadline(const march_h3_host_t *h) {
    if (h->full_since) return march_mono_ns() + TX_RETRY;
    if (h->todo) return 0;
    uint64_t d = mq_endpoint_deadline(h->ep), s = h->sweep_at;
    if (s != MQ_NEVER && s < h->swept + SWEEP_APART) s = h->swept + SWEEP_APART;
    return s < d ? s : d;
}

static march_h3_host_t *h3_open(int port, void *pipeline) {
    march_h3_host_t *h = calloc(1, sizeof *h);
    if (!h) return NULL;
    h->pipeline = pipeline;
    h->todo_tail = &h->todo;
    h->sweep_at = MQ_NEVER;
    h->so.fd = march_quic_socket(AF_INET);
    if (h->so.fd < 0) goto fail;
    struct sockaddr_in a;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = march_http_bind_addr;
    a.sin_port = htons((uint16_t)port);
    h->so.local_len = sizeof h->so.local;
    if (bind(h->so.fd, (struct sockaddr *)&a, sizeof a) != 0
        || getsockname(h->so.fd, (struct sockaddr *)&h->so.local, &h->so.local_len) != 0) goto fail;
    h->so.wildcard = march_quic_addr_is_any(&h->so.local);

    march_h3_config_default(&h->cfg, march_http_max_request());
    h->cfg.header_ns   = (uint64_t)g_march_https.header_secs * SEC;
    h->cfg.progress_ns = (uint64_t)g_march_https.progress_secs * SEC;
    h->cfg.idle_ns     = (uint64_t)g_march_https.idle_secs * SEC;
    mq_config_t g;
    if (mq_config_default(&g) != 0) { errno = EIO; goto fail; }
    h->cfg.max_streams = g.max_streams_bidi;
    g.conn_window = g.max_streams_bidi * g.stream_window;      /* see march_h3_config_t.max_bodies */
    g.max_send_growth = SEND_GROWTH;
    g.handshake_timeout = (uint64_t)g_march_https.handshake_secs * SEC;
    /* Silence, for whatever reason: HTTP/3's own limits should pass first, as
     * they tell the client. */
    uint64_t longest = h->cfg.idle_ns;
    if (h->cfg.header_ns > longest) longest = h->cfg.header_ns;
    if (h->cfg.progress_ns > longest) longest = h->cfg.progress_ns;
    g.idle_timeout = longest + 5 * SEC;
    h->keep_alive = g.idle_timeout / 3 < KEEP_ALIVE ? g.idle_timeout / 3 : KEEP_ALIVE;
    if (!(h->ep = mq_endpoint_new(&g))) { errno = ENOMEM; goto fail; }
    take_cert(h);
    return h;
fail:;
    int e = errno;
    if (h->so.fd >= 0) close(h->so.fd);
    free(h);
    errno = e;
    return NULL;
}

static int h3_fd(const march_h3_host_t *h) { return h->so.fd; }

static void h3_stop(march_h3_host_t *h) {
    h->stopping = 1;
    mq_endpoint_refuse(h->ep);
    uint64_t now = march_mono_ns();
    for (h3c *c = h->conns; c; c = c->next) { march_h3_conn_shutdown(c->h3, now); look_at(c); }
}

/* A closed connection stays in the engine for a moment, to say so again to a
 * client that missed it.  One in its handshake is not waited for: anyone can
 * start those. */
static int h3_idle(const march_h3_host_t *h) {
    mq_endpoint_stats_t s;
    mq_endpoint_stats(h->ep, &s);
    return !h->conns && !h->todo && !h->tx.n && s.conns <= s.half_open;
}

static void h3_close(march_h3_host_t *h) {
    uint64_t now = march_mono_ns();
    h->todo = NULL;
    h->todo_tail = &h->todo;
    for (h3c *c; (c = h->conns);) {
        c->todo = 0;
        mq_conn_close(c->q, 0x100 /* H3_NO_ERROR */, "", 0, now);
        (void)send_conn(h, c->q);
        conn_free(h, c, now);
    }
    (void)tx_flush(h, now);
    mq_endpoint_free(h->ep);
    close(h->so.fd);
    free(h);
}

static const march_h3_ops_t h3_ops = {h3_open, h3_fd, h3_turn, h3_deadline, h3_stop, h3_idle, h3_close};

/* Before the certificate is configured, or the first pair is missed. */
void march_http_server_set_http3(int64_t on) {
    g_march_https.http3 = on != 0;
    if (!on || g_march_h3_ops) return;
    g_march_h3_ops = &h3_ops;
    mts_slot_add_consumer(on_cert, NULL);
}

#endif
