/* runtime/march_h3_host.c — HTTP/3 on the event loop: one UDP socket, the QUIC
 * endpoint on it (march_quic_engine.h) and an HTTP/3 engine for each connection
 * (march_h3_conn.h).  Requests run as the loop's jobs (march_http_mux.h).
 *
 * On Linux there is one such host for each loop thread the server has, up to
 * MAX_SHARDS: their sockets share the port, and the kernel sends each client to
 * one by its address.  When a client's address changes, its packets may come to
 * another host.  Connection IDs say whose they are (march_quic_engine.h), and
 * that host passes them on through the owner's inbox.  Elsewhere there is one
 * host: macOS does not spread clients over sockets like that.
 *
 * The threads have no TCP listener: a loop busy with QUIC must not slow the TCP
 * ones.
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
#if defined(__linux__)
#  include <sys/eventfd.h>
#  define MAX_SHARDS 8
#else
#  define MAX_SHARDS 1
#endif

#define INBOX_MAX     1024           /* datagrams passed on and not read yet; more are lost */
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

typedef struct passed {
    struct passed *next;
    mq_path_t path;
    uint8_t   ecn;
    size_t    n;
    uint8_t   data[];
} passed;
/* The hosts of one port.  It outlives them all. */
typedef struct {
    _Atomic int refs;
    unsigned    n;
    struct {
        pthread_mutex_t mu;
        passed         *head, **tail;
        int             count;
        int             wake;        /* an eventfd; -1: the host is closed, or alone */
    } in[MAX_SHARDS];
} h3_group;

struct march_h3_host {
    h3_group         *group;
    unsigned          shard;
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

/* ── Between the hosts of a port ──────────────────────────────────────── */

static void group_unref(h3_group *g) {
    if (atomic_fetch_sub(&g->refs, 1) != 1) return;
    for (unsigned i = 0; i < g->n; i++) pthread_mutex_destroy(&g->in[i].mu);
    free(g);
}

/* The engine's cfg.elsewhere: a client of [owner]'s has a new address. */
static void pass_on(void *ud, unsigned owner, const mq_path_t *path, uint8_t ecn, const uint8_t *p, size_t n) {
#if defined(__linux__)
    h3_group *g = ((march_h3_host_t *)ud)->group;
    passed *d = malloc(sizeof *d + n);
    if (!d) return;                          /* lost, as it could be on its way */
    d->next = NULL; d->path = *path; d->ecn = ecn; d->n = n;
    memcpy(d->data, p, n);
    pthread_mutex_lock(&g->in[owner].mu);
    int take = g->in[owner].wake >= 0 && g->in[owner].count < INBOX_MAX;
    if (take) {
        uint64_t one = 1;
        *g->in[owner].tail = d;
        g->in[owner].tail = &d->next;
        if (g->in[owner].count++ == 0) (void)!write(g->in[owner].wake, &one, sizeof one);
    }
    pthread_mutex_unlock(&g->in[owner].mu);
    if (!take) free(d);
#else
    (void)ud; (void)owner; (void)path; (void)ecn; (void)p; (void)n;
#endif
}

/* All that has been passed to [h]. */
static passed *inbox_take(march_h3_host_t *h, int closing) {
    h3_group *g = h->group;
    if (g->n == 1) return NULL;
    pthread_mutex_lock(&g->in[h->shard].mu);
    passed *d = g->in[h->shard].head;
    int wake = g->in[h->shard].wake;
    g->in[h->shard].head = NULL;
    g->in[h->shard].tail = &g->in[h->shard].head;
    g->in[h->shard].count = 0;
    uint64_t v;
    if (d && wake >= 0) (void)!read(wake, &v, sizeof v);
    if (closing && wake >= 0) { close(wake); g->in[h->shard].wake = -1; }
    pthread_mutex_unlock(&g->in[h->shard].mu);
    return d;
}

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
        if ((h->full_since || h->tx.n == MARCH_QUIC_TX_BATCH) && !tx_flush(h, now)) return 0;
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
    int more = 1;
    for (int k = 0; more && k < RX_BATCHES; k++) {
        more = march_quic_sock_recv(&h->so, &h->rx);
        uint64_t now = march_mono_ns();
        const mq_path_t *path;
        const uint8_t *p;
        uint8_t ecn;
        for (size_t n; march_quic_sock_next(&h->so, &h->rx, &path, &ecn, &p, &n);) {
            mq_conn_t *q = mq_feed(h->ep, path, ecn, p, n, now);
            if (q) attend(h, q);
        }
    }
    uint64_t now = march_mono_ns();
    for (passed *d = inbox_take(h, 0), *next; d; d = next) {
        mq_conn_t *c = mq_feed(h->ep, &d->path, d->ecn, d->data, d->n, now);
        if (c) attend(h, c);
        next = d->next;
        free(d);
    }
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
        if (h->tx.n == MARCH_QUIC_TX_BATCH && !tx_flush(h, now)) return 0;
        int i = h->tx.n;
        h->tx.m[i].ecn = 0;
        if (!(h->tx.m[i].len = mq_endpoint_send(h->ep, &h->tx.m[i].path, h->tx.buf[i]))) break;
        h->tx.n++;
    }
    (void)tx_flush(h, now);
    return more;
}

static uint64_t h3_deadline(const march_h3_host_t *h) {
    if (h->full_since) return march_mono_ns() + TX_RETRY;
    if (h->todo) return 0;
    uint64_t d = mq_endpoint_deadline(h->ep), s = h->sweep_at;
    if (s != MQ_NEVER && s < h->swept + SWEEP_APART) s = h->swept + SWEEP_APART;
    return s < d ? s : d;
}

/* A UDP socket on [port].  -1 with errno. */
static int bind_port(int port, int shared) {
    int fd = march_quic_socket(AF_INET), one = 1;
    if (fd < 0) return -1;
    struct sockaddr_in a;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = march_http_bind_addr;
    a.sin_port = htons((uint16_t)port);
    if ((!shared || setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) == 0)
        && bind(fd, (struct sockaddr *)&a, sizeof a) == 0) return fd;
    int e = errno;
    close(fd);
    errno = e;
    return -1;
}

/* Takes [fd] and [wake], also when it fails. */
static march_h3_host_t *host_new(h3_group *group, unsigned shard, int fd, int wake, mq_config_t *g, void *pipeline) {
    march_h3_host_t *h = calloc(1, sizeof *h);
    if (h) {
        h->pipeline = pipeline;
        h->todo_tail = &h->todo;
        h->sweep_at = MQ_NEVER;
        h->so.fd = fd;
        h->so.local_len = sizeof h->so.local;
        march_h3_config_default(&h->cfg, march_http_max_request());
        h->cfg.header_ns   = (uint64_t)g_march_https.header_secs * SEC;
        h->cfg.progress_ns = (uint64_t)g_march_https.progress_secs * SEC;
        h->cfg.idle_ns     = (uint64_t)g_march_https.idle_secs * SEC;
        h->cfg.max_streams = g->max_streams_bidi;
        h->keep_alive = g->idle_timeout / 3 < KEEP_ALIVE ? g->idle_timeout / 3 : KEEP_ALIVE;
        h->group = group;
        h->shard = g->shard = shard;
        g->ud = h;
        errno = ENOMEM;
        if (getsockname(fd, (struct sockaddr *)&h->so.local, &h->so.local_len) == 0 && (h->ep = mq_endpoint_new(g))) {
            h->so.wildcard = march_quic_addr_is_any(&h->so.local);
            pthread_mutex_init(&group->in[shard].mu, NULL);
            group->in[shard].tail = &group->in[shard].head;
            group->in[shard].wake = wake;
            take_cert(h);
            return h;
        }
    }
    int e = errno;
    free(h);
    close(fd);
    if (wake >= 0) close(wake);
    errno = e;
    return NULL;
}

/* The limits are the server's, so each host has its share.  A share of the
 * buffers below this would slow one client that is far away and alone. */
#define BUFFERED_LEAST (64u << 20)
static uint32_t share(uint32_t all, unsigned n) { return (all + n - 1) / n; }

static int h3_open(int port, void *pipeline, int want, march_h3_host_t **out) {
    unsigned n = want < 1 ? 1 : want > MAX_SHARDS ? MAX_SHARDS : (unsigned)want;
    mq_config_t g;
    if (mq_config_default(&g) != 0) { errno = EIO; return 0; }
    g.conn_window = g.max_streams_bidi * g.stream_window;      /* see march_h3_config_t.max_bodies */
    g.max_send_growth = SEND_GROWTH;
    g.handshake_timeout = (uint64_t)g_march_https.handshake_secs * SEC;
    /* Silence, for whatever reason: HTTP/3's own limits should pass first, as
     * they tell the client. */
    int longest = g_march_https.idle_secs;
    if (g_march_https.header_secs > longest) longest = g_march_https.header_secs;
    if (g_march_https.progress_secs > longest) longest = g_march_https.progress_secs;
    g.idle_timeout = (uint64_t)(longest + 5) * SEC;

    /* All the sockets are bound before one is read: with each that joins, the
     * kernel sends some clients to another than before. */
    int fd[MAX_SHARDS], wake[MAX_SHARDS];
    h3_group *group = calloc(1, sizeof *group);
    if (!group) { errno = ENOMEM; return 0; }
    /* Alone first: a port that is taken is an error, not one to share. */
    if ((fd[0] = bind_port(port, 0)) < 0) { int e = errno; free(group); errno = e; return 0; }
    wake[0] = -1;
#if defined(__linux__)
    if (n > 1) {
        struct sockaddr_in a;
        socklen_t len = sizeof a;
        int alone = fd[0], e = 0;
        unsigned got = 0;
        if (getsockname(alone, (struct sockaddr *)&a, &len) == 0) port = ntohs(a.sin_port);
        close(alone);
        for (; got < n; got++) {
            wake[got] = -1;
            if ((fd[got] = bind_port(port, 1)) < 0) { e = errno; break; }
            if ((wake[got] = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC)) < 0) { e = errno; close(fd[got]); break; }
        }
        if (got == 0) { free(group); errno = e; return 0; }
        n = got;
    }
#endif
    group->n = g.shards = n;
    g.elsewhere = pass_on;
    g.max_conns = share(g.max_conns, n);
    g.max_half_open = share(g.max_half_open, n);
    g.retry_half_open = share(g.retry_half_open, n);
    g.max_buffered /= n;
    if (g.max_buffered < BUFFERED_LEAST) g.max_buffered = BUFFERED_LEAST;
    atomic_store(&group->refs, (int)n);
    int made = 0, e = 0;
    for (unsigned i = 0; i < n; i++) {
        march_h3_host_t *h = host_new(group, i, fd[i], wake[i], &g, pipeline);
        if (h) { out[made++] = h; continue; }
        /* Its clients go to the others; nobody has an ID of its. */
        e = errno;
        pthread_mutex_init(&group->in[i].mu, NULL);
        group->in[i].wake = -1;
        group_unref(group);
    }
    OPENSSL_cleanse(&g, sizeof g);
    if (!made) errno = e;
    return made;
}

static void h3_fds(const march_h3_host_t *h, int fd[2]) {
    fd[0] = h->so.fd;
    fd[1] = h->group->in[h->shard].wake;     /* only this thread changes it */
}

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
    for (passed *d = inbox_take(h, 1), *next; d; d = next) { next = d->next; free(d); }
    group_unref(h->group);
    free(h);
}

static const march_h3_ops_t h3_ops = {h3_open, h3_fds, h3_turn, h3_deadline, h3_stop, h3_idle, h3_close};

/* Before the certificate is configured, or the first pair is missed. */
void march_http_server_set_http3(int64_t on) {
    g_march_https.http3 = on != 0;
    if (!on || g_march_h3_ops) return;
    g_march_h3_ops = &h3_ops;
    mts_slot_add_consumer(on_cert, NULL);
}

#endif
