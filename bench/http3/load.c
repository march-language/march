/* bench/http3/load.c — HTTP/3 load for bench/http3/run.sh, on March's own QUIC
 * engine and UDP code.
 *
 *   load PORT PATH SECONDS THREADS CONNS STREAMS [UPLOAD_BYTES]
 *
 * Each thread has CONNS connections, each on its own socket and port, and keeps
 * STREAMS requests going on each.  Prints: requests bytes seconds. */
#include "march_quic_sock.h"

#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

int march_errno_now(void) { return errno; }   /* march_scheduler.c's */

#define DIE(...) do { fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); exit(1); } while (0)
static uint64_t clock_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}

static int port, nconns, nstreams;
static size_t upload;
static uint64_t seconds;
static _Atomic uint64_t t_start, t_end;        /* measured between them */
static uint8_t request[256], *body;
static size_t request_len;
static atomic_int up;

typedef struct { int64_t id; size_t head, sent; int ended; } strm;
typedef struct {
    march_quic_sock_t so;
    mq_endpoint_t *ep;
    mq_conn_t *q;
    int connected;
    strm *s;
} conn;
typedef struct { pthread_t t; uint64_t requests, bytes; } worker;

static size_t field(uint8_t *p, int name, const char *v) {     /* a literal with a static name */
    size_t n = 0;
    p[n++] = (uint8_t)(0x50 | (name < 15 ? name : 15));
    if (name >= 15) p[n++] = (uint8_t)(name - 15);
    p[n++] = (uint8_t)strlen(v);
    memcpy(p + n, v, strlen(v));
    return n + strlen(v);
}
static void make_request(const char *path) {
    uint8_t h[200] = {0, 0};
    size_t n = 2;
    h[n++] = upload ? 0xc0 | 21 : 0xc0 | 17;   /* :method PUT or GET */
    h[n++] = 0xc0 | 23;                        /* :scheme https */
    n += field(h + n, 1, path);
    n += field(h + n, 0, "localhost");
    request[0] = 1;                            /* HEADERS */
    request[1] = 0x40 | (uint8_t)(n >> 8); request[2] = (uint8_t)n;
    memcpy(request + 3, h, n);
    request_len = 3 + n;
    if (upload) {
        request[request_len++] = 0;            /* DATA */
        for (int i = 3; i >= 0; i--) request[request_len++] = (uint8_t)((upload >> (8 * i)) | (i == 3 ? 0x80 : 0));
        body = calloc(1, upload);
    }
}

static void conn_open(conn *c, SSL_CTX *tls) {
    memset(c, 0, sizeof *c);
    c->so.fd = march_quic_socket(AF_INET);
    c->so.client = 1;
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    c->so.local_len = sizeof c->so.local;
    if (c->so.fd < 0 || connect(c->so.fd, (struct sockaddr *)&a, sizeof a) != 0
        || getsockname(c->so.fd, (struct sockaddr *)&c->so.local, &c->so.local_len) != 0) DIE("socket: %s", strerror(errno));
    memcpy(&c->so.peer, &a, sizeof a);
    mq_config_t g;
    mq_config_default(&g);
    g.stream_window = 16u << 20;
    g.conn_window = 64u << 20;
    g.max_send_growth = 8u << 20;
    c->ep = mq_endpoint_new(&g);
    SSL *ssl = SSL_new(tls);
    SSL_set_alpn_protos(ssl, (const uint8_t *)"\2h3", 3);
    SSL_set_tlsext_host_name(ssl, "localhost");
    mq_path_t p;
    memset(&p, 0, sizeof p);
    p.local = c->so.local; p.local_len = c->so.local_len;
    p.remote = c->so.peer; p.remote_len = sizeof a;
    if (!(c->q = mq_connect(c->ep, ssl, &p, clock_ns()))) DIE("mq_connect");
    c->s = calloc((size_t)nstreams, sizeof *c->s);
    for (int i = 0; i < nstreams; i++) c->s[i].id = -1;
}

/* Returns 1 when it did something. */
static int stream_turn(worker *w, conn *c, strm *s, uint64_t now) {
    static _Thread_local uint8_t buf[1 << 18];
    size_t k;
    uint64_t code;
    int busy = 0;
    if (s->id < 0) {
        if (mq_stream_open(c->q, 0, &s->id) != MQ_OK) { s->id = -1; return 0; }
        s->head = s->sent = 0; s->ended = 0;
        busy = 1;
    }
    while (!s->ended) {
        const uint8_t *p = s->head < request_len ? request + s->head : body + s->sent;
        size_t n = s->head < request_len ? request_len - s->head : upload - s->sent;
        if (n == 0) { mq_stream_finish(c->q, s->id); s->ended = busy = 1; break; }
        if (n > 65536) n = 65536;
        if (mq_stream_write(c->q, s->id, p, n, &k, &code) != MQ_OK) DIE("write");
        if (s->head < request_len) s->head += k; else s->sent += k;
        if (k) busy = 1;
        if (k < n) break;
    }
    int in = now >= t_start && now < t_end;
    mq_rc r;
    while ((r = mq_stream_read(c->q, s->id, buf, sizeof buf, &k, &code)) == MQ_OK) { if (in) w->bytes += k; busy = 1; }
    if (r == MQ_FIN) {
        if (!s->ended) DIE("an answer before the request's end");
        if (in) { w->requests++; w->bytes += upload; }
        s->id = -1;
        return 1;
    }
    if (r != MQ_AGAIN) DIE("read: %d, code %llu", r, (unsigned long long)code);
    return busy;
}

static void *work(void *arg) {
    worker *w = arg;
    conn *cs = calloc((size_t)nconns, sizeof *cs);
    struct pollfd *fds = calloc((size_t)nconns, sizeof *fds);
    march_quic_rx_t *rx = malloc(sizeof *rx);
    march_quic_tx_t *tx = malloc(sizeof *tx);
    SSL_CTX *tls = SSL_CTX_new(TLS_client_method());
    for (int i = 0; i < nconns; i++) { conn_open(&cs[i], tls); fds[i] = (struct pollfd){cs[i].so.fd, POLLIN, 0}; }
    int waiting = nconns;
    for (;;) {
        uint64_t now = clock_ns(), until = now + 1000 * MQ_MS;
        if (waiting == 0 && now >= t_end) break;
        for (int i = 0; i < nconns; i++) {
            conn *c = &cs[i];
            const mq_path_t *path;
            const uint8_t *p;
            uint8_t ecn;
            int more = 1;
            for (int k = 0; more && k < 4; k++) {
                more = march_quic_sock_recv(&c->so, rx);
                for (size_t n; march_quic_sock_next(&c->so, rx, &path, &ecn, &p, &n);) mq_feed(c->ep, path, ecn, p, n, now);
            }
            while (mq_tick(c->ep, now)) {}
            mq_event_t e;
            while (mq_conn_event(c->q, &e)) {
                if (e.kind == MQ_EV_CONNECTED) {
                    c->connected = 1;
                    /* Everyone starts together. */
                    if (--waiting == 0) atomic_fetch_sub(&up, 1);
                }
                if (e.kind == MQ_EV_CLOSED) {
                    uint64_t code; const char *why;
                    int kind = mq_conn_closed(c->q, &code, &why);
                    DIE("closed: %d, code %llu %s", kind, (unsigned long long)code, why);
                }
            }
            int busy = more;
            if (c->connected && atomic_load(&up) == 0)
                for (int k = 0; k < nstreams; k++) busy |= stream_turn(w, c, &c->s[k], now);
            for (;;) {
                for (tx->n = tx->from = 0; tx->n < MARCH_QUIC_TX_BATCH; tx->n++)
                    if (!(tx->m[tx->n].len = mq_conn_send(c->q, &tx->m[tx->n].path, &tx->m[tx->n].ecn, tx->buf[tx->n], now))) break;
                if (!tx->n) break;
                while (march_quic_sock_send(&c->so, tx)) { struct pollfd f = {c->so.fd, POLLOUT, 0}; poll(&f, 1, 5); }
            }
            uint64_t d = mq_endpoint_deadline(c->ep);
            if (busy) until = 0;
            else if (d < until) until = d;
        }
        if (atomic_load(&up) == 0 && t_end == UINT64_MAX) { usleep(100); continue; }
        now = clock_ns();
        if (atomic_load(&up) != 0 && until > now + 5 * MQ_MS) until = now + 5 * MQ_MS;
        uint64_t left = until > now ? until - now : 0;
        struct timespec ts = {(time_t)(left / 1000000000u), (long)(left % 1000000000u)};
        ppoll(fds, (nfds_t)nconns, &ts, NULL);
    }
    /* Or the server, when it stops, waits for them. */
    for (int i = 0; i < nconns; i++) {
        conn *c = &cs[i];
        mq_conn_close(c->q, 0x100, "", 0, clock_ns());
        tx->from = 0; tx->n = 1;
        if ((tx->m[0].len = mq_conn_send(c->q, &tx->m[0].path, &tx->m[0].ecn, tx->buf[0], clock_ns()))) march_quic_sock_send(&c->so, tx);
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc < 7) DIE("usage: load PORT PATH SECONDS THREADS CONNS STREAMS [UPLOAD_BYTES]");
    port = atoi(argv[1]);
    seconds = strtoull(argv[3], NULL, 10);
    int nthreads = atoi(argv[4]);
    nconns = atoi(argv[5]);
    nstreams = atoi(argv[6]);
    upload = argc > 7 ? strtoull(argv[7], NULL, 10) : 0;
    make_request(argv[2]);
    atomic_store(&t_start, UINT64_MAX);
    atomic_store(&t_end, UINT64_MAX);
    atomic_store(&up, nthreads);
    worker *w = calloc((size_t)nthreads, sizeof *w);
    uint64_t t0 = clock_ns();
    for (int i = 0; i < nthreads; i++) pthread_create(&w[i].t, NULL, work, &w[i]);
    while (atomic_load(&up) > 0) { if (clock_ns() - t0 > 10000 * MQ_MS) DIE("no connection in 10 s"); usleep(1000); }
    t_start = clock_ns() + 500 * MQ_MS;          /* the congestion windows have grown */
    t_end = t_start + seconds * 1000 * MQ_MS;
    while (clock_ns() < t_start) usleep(200);
    puts("start"); fflush(stdout);
    while (clock_ns() < t_end) usleep(200);
    puts("stop"); fflush(stdout);
    uint64_t requests = 0, bytes = 0;
    for (int i = 0; i < nthreads; i++) { pthread_join(w[i].t, NULL); requests += w[i].requests; bytes += w[i].bytes; }
    printf("%llu %llu %llu\n", (unsigned long long)requests, (unsigned long long)bytes, (unsigned long long)seconds);
    return 0;
}
