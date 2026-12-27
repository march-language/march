/* runtime/march_quic.c — QUIC connections and streams behind stdlib/quic.march.
 *
 * The host of march_quic_engine: sockets, one driver per endpoint, and the
 * places where a green thread waits.
 *
 * The driver is a daemon green thread.  It receives datagrams in batches, feeds
 * them to the engine, runs what is due, and sleeps until a datagram, the next
 * deadline or a poke.  Any thread may send: a write queues its data under the
 * connection's lock, builds datagrams there, and sends them after letting go.
 *
 * Locks, in the order they are taken: quic_conn.mu, quic_ep.mu, quic_ep.leaf.
 * Nothing parks, makes a system call or touches the March heap under one of
 * them (the poke, one write to an eventfd that cannot block, is the exception).
 *
 * Who frees what.  Every March handle is a "user" of its connection.  The
 * driver alone frees the engine's connection, when it is over and nobody can
 * read from it any more; qc->c is NULL from then on.  A connection nobody uses
 * is closed once its streams are over.  A quic_conn lives while it has a user,
 * is listed for the driver, or has an engine connection.
 *
 * Built with MARCH_QUIC, and only for a program that uses QUIC
 * (bin/stage_backend.ml).  Without it (the REPL's runtime) there is no ngtcp2,
 * and every call fails.
 * Design: specs/plans/2026-12-27-quic-slice3-stdlib.md. */

#if defined(__linux__) && !defined(_GNU_SOURCE)
#  define _GNU_SOURCE       /* recvmmsg, sendmmsg, in6_pktinfo */
#endif
#if defined(__APPLE__)
#  define __APPLE_USE_RFC_3542
#endif

#include "march_runtime.h"
#include "march_scheduler.h"
#include "march_quic.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ── March values ─────────────────────────────────────────────────────── */

/* The first field of an error; stdlib/quic.march's error_of reads them. */
enum {
    QE_OPEN = 1, QE_HANDSHAKE, QE_TRANSPORT, QE_PEER, QE_RESET, QE_STOPPED, QE_IDLE, QE_TIMEOUT, QE_CLOSED
};
typedef struct { int kind; uint64_t code; size_t len; char msg[256]; } qerr;

static void *result(int tag, void *field) {
    void *r = march_alloc(16 + 8);
    ((march_hdr *)r)->tag = tag;
    *(void **)((char *)r + 16) = field;
    return r;
}
static void *tagged(int64_t v) { return (void *)(intptr_t)((v << 1) | 1); }
static void *err_of(const qerr *e) {
    void *s = march_string_lit(e->msg, (int64_t)e->len);
    void *t = march_alloc(16 + 24);
    *(void **)((char *)t + 16) = tagged(e->kind);
    *(void **)((char *)t + 24) = tagged((int64_t)e->code);
    *(void **)((char *)t + 32) = s;
    return result(1, t);
}
static void *err_text(int kind, const char *msg) {
    qerr e = {kind, 0, 0, ""};
    snprintf(e.msg, sizeof e.msg, "%s", msg);
    e.len = strlen(e.msg);
    return err_of(&e);
}
static void *pair(void *a, void *b) {
    void *t = march_alloc(16 + 16);
    *(void **)((char *)t + 16) = a;
    *(void **)((char *)t + 24) = b;
    return t;
}

#ifndef MARCH_QUIC

static void *no_quic(void) { return err_text(QE_OPEN, "QUIC is not available in the REPL: compile the program"); }
void   *march_quic_listen(void *h, int64_t p, void *c, void *k, int64_t f, void *a, void *o)
    { (void)h; (void)p; (void)c; (void)k; (void)f; (void)a; (void)o; return no_quic(); }
void   *march_quic_connect(void *h, int64_t p, int64_t m, void *t, void *a, void *o)
    { (void)h; (void)p; (void)m; (void)t; (void)a; (void)o; return no_quic(); }
void   *march_quic_accept(int64_t e, int64_t t)                      { (void)e; (void)t; return no_quic(); }
void   *march_quic_open(int64_t c, int64_t u, int64_t t)             { (void)c; (void)u; (void)t; return no_quic(); }
void   *march_quic_accept_stream(int64_t c, int64_t u, int64_t t)    { (void)c; (void)u; (void)t; return no_quic(); }
void   *march_quic_write(int64_t s, void *d, int64_t t)              { (void)s; (void)d; (void)t; return no_quic(); }
void   *march_quic_finish(int64_t s)                                 { (void)s; return no_quic(); }
void    march_quic_reset(int64_t s, int64_t code)                    { (void)s; (void)code; }
void   *march_quic_read(int64_t s, int64_t m, int64_t t)             { (void)s; (void)m; (void)t; return no_quic(); }
void    march_quic_stop(int64_t s, int64_t code)                     { (void)s; (void)code; }
void   *march_quic_conn_info(int64_t c)
    { (void)c; void *a = march_string_lit("", 0); return pair(a, march_string_lit("", 0)); }
void   *march_quic_stats(int64_t c)                                  { (void)c; return march_alloc(16); }
void    march_quic_close(int64_t c, int64_t code, void *r)           { (void)c; (void)code; (void)r; }
int64_t march_quic_local_port(int64_t e)                             { (void)e; return 0; }
void    march_quic_close_endpoint(int64_t e, int64_t d)              { (void)e; (void)d; }

#else

#include "march_quic_engine.h"
#include "march_tls_server.h"

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <openssl/err.h>
#include <openssl/x509v3.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>
#if defined(__linux__)
#  include <sys/eventfd.h>
#endif

#define BATCH      16                 /* datagrams a system call sends or receives */
#define RX_SIZE    2048               /* more than we let a peer send at once */
#define LINGER_NS  (30000 * MQ_MS)    /* for a connection nobody holds to deliver what it was given */
#define TX_WAIT_MS 20                 /* for room in the socket; then the datagrams are lost */
#define SOCK_BUF   (4 << 20)
#define MAX_CODE   ((INT64_C(1) << 62) - 1)
#define FOREVER    INT64_MAX

static void *ok_int(int64_t v) { return result(0, tagged(v)); }

/* ── Waiting ──────────────────────────────────────────────────────────── */

typedef struct waiter { march_proc *proc; struct waiter *next, **at; } waiter;
typedef struct { waiter *head; } waitq;

/* All of these with the queue's mutex held. */
static void wake_all(waitq *q) {
    for (waiter *w = q->head; w; w = w->next) if (w->proc) march_sched_wake(w->proc);
}
/* 0: [deadline] (march_now_ms's clock; 0: do not wait) has passed.  1: look
 * again; that may be for no reason.  The caller's record can live on its stack:
 * a green thread that is killed still returns from its park. */
__attribute__((noinline))
static int wait_on(pthread_mutex_t *m, waitq *q, int64_t deadline) {
    int64_t now = deadline > 0 ? march_now_ms() : 0;
    if (now >= deadline) return 0;
    waiter w = {march_sched_current(), q->head, &q->head};
    if (q->head) q->head->at = &w.next;
    q->head = &w;
    pthread_mutex_unlock(m);
    if (w.proc) {
        (void)march_sched_park_self_until(deadline - now < 60000 ? deadline : now + 60000);
    } else {                                 /* not a green thread */
        struct timespec ms = {0, 1000000};
        (void)nanosleep(&ms, NULL);
    }
    pthread_mutex_lock(m);
    *w.at = w.next;
    if (w.next) w.next->at = w.at;
    return 1;
}
static int64_t deadline_of(int64_t timeout_ms) {
    if (timeout_ms == 0) return 0;
    int64_t now = march_now_ms();
    return timeout_ms < 0 || timeout_ms > FOREVER - now ? FOREVER : now + timeout_ms;
}

/* ── State ────────────────────────────────────────────────────────────── */

typedef struct quic_conn quic_conn;

typedef struct quic_stream {
    quic_conn *qc;
    int64_t id;
    atomic_int refs;                         /* its handles; 1 while it waits in [arrived] */
    waitq rd, wr;
    struct quic_stream *next, **at;          /* qc->streams */
    struct quic_stream *arrived_next;
    unsigned rd_closed : 1, wr_closed : 1;   /* that handle is closed: wake with Closed */
    unsigned finished : 1, at_end : 1, reset : 1, stopped : 1;
    uint64_t rd_code, wr_code;
} quic_stream;

typedef struct { quic_stream *head, **tail; } arrivals;

typedef struct quic_ep {
    pthread_mutex_t mu, leaf;
    atomic_int refs;                         /* the handle, the driver, each quic_conn */
    mq_endpoint_t *mq;
    SSL_CTX *ctx;
    unsigned char *alpn;                     /* the server's, which ctx's callback reads */
    unsigned alpn_len;
    int fd, wake_rd, wake_wr;
    int client, port, wildcard;
    struct sockaddr_storage local, peer;     /* peer: a client's */
    socklen_t local_len;
    atomic_int no_ecn;                       /* the kernel refuses to mark */
    /* The driver sleeps until then; 0 while it is awake or has been poked. */
    _Atomic uint64_t asleep_until;
    /* Under mu: */
    quic_conn *look;                         /* the driver must look at these */
    quic_conn *queue_head, **queue_tail;     /* accepted, not yet taken */
    waitq acceptors, leaving;
    int nlive;                               /* connections with an engine connection */
    unsigned closing : 1;                    /* no handle, or it is being closed: refuse */
    unsigned kill : 1;                       /* close every connection now */
    unsigned dead : 1;                       /* the driver has gone, and the port with it */
    /* The driver's own: */
    quic_conn *live, *linger_head, **linger_tail, *touched;
    struct rx *rx;
} quic_ep;

struct quic_conn {
    pthread_mutex_t mu;
    quic_ep *ep;
    atomic_int refs;                         /* users, the driver, ep->look */
    mq_conn_t *c;
    int users;                               /* March handles, or the accept queue */
    waitq state, openers[2], takers[2];      /* [uni] */
    arrivals arrived[2];
    quic_stream *streams;
    unsigned connected : 1, ended : 1;
    unsigned flushing : 1, reflush : 1;
    unsigned handle_closed : 1;
    mq_close_kind why;
    qerr end;                                /* once ended */
    mq_conn_stats_t stats;                   /* once c is gone */
    struct sockaddr_storage remote;
    char alpn[256];
    int listed;                              /* under ep->mu */
    quic_conn *look_next, *queue_next, **queue_at;   /* queue_at: NULL unless it waits for accept */
    /* The driver's: */
    quic_conn *live_next, **live_at;
    quic_conn *linger_next, **linger_at;
    quic_conn *touched_next, *seen_next;
    int is_touched;
    uint64_t linger_until;
};

static void ep_unref(quic_ep *ep) {
    if (atomic_fetch_sub(&ep->refs, 1) != 1) return;
    SSL_CTX_free(ep->ctx);
    free(ep->alpn);
    pthread_mutex_destroy(&ep->mu);
    pthread_mutex_destroy(&ep->leaf);
    free(ep);
}
static void conn_unref(quic_conn *qc) {
    if (atomic_fetch_sub(&qc->refs, 1) != 1) return;
    ep_unref(qc->ep);
    pthread_mutex_destroy(&qc->mu);
    free(qc);
}

/* Under ep->mu. */
static void poke(quic_ep *ep) {
    if (ep->dead || atomic_exchange(&ep->asleep_until, 0) == 0) return;
    uint64_t one = 1;
    while (write(ep->wake_wr, &one, ep->wake_wr == ep->wake_rd ? 8 : 1) < 0 && errno == EINTR) {}
}
/* Under qc->mu: have the driver look at it. */
static void ask_driver(quic_conn *qc) {
    quic_ep *ep = qc->ep;
    pthread_mutex_lock(&ep->mu);
    if (!qc->listed && !ep->dead) {
        qc->listed = 1;
        atomic_fetch_add(&qc->refs, 1);
        qc->look_next = ep->look;
        ep->look = qc;
        poke(ep);
    }
    pthread_mutex_unlock(&ep->mu);
}

static void leaf_lock(void *ud)   { pthread_mutex_lock(&((quic_ep *)ud)->leaf); }
static void leaf_unlock(void *ud) { pthread_mutex_unlock(&((quic_ep *)ud)->leaf); }
/* No user yet: only this thread knows the connection. */
static void engine_lock(void *ud, mq_conn_t *c) {
    (void)ud;
    quic_conn *qc = mq_conn_user(c);
    if (qc) pthread_mutex_lock(&qc->mu);
}
static void engine_unlock(void *ud, mq_conn_t *c) {
    (void)ud;
    quic_conn *qc = mq_conn_user(c);
    if (qc) pthread_mutex_unlock(&qc->mu);
}

/* ── Datagrams ────────────────────────────────────────────────────────── */

typedef union { struct cmsghdr h; char b[CMSG_SPACE(sizeof(struct in6_pktinfo)) + CMSG_SPACE(sizeof(int))]; } control;

typedef struct {
    int n;
    struct { size_t len; uint8_t ecn; mq_path_t path; } m[BATCH];
    uint8_t buf[BATCH][MQ_MAX_DATAGRAM];
} tx_batch;

struct rx {
#if defined(__linux__)
    struct mmsghdr mm[BATCH];
#else
    struct { struct msghdr msg_hdr; unsigned msg_len; } mm[BATCH];
#endif
    struct iovec iov[BATCH];
    struct sockaddr_storage from[BATCH];
    control ctl[BATCH];
    uint8_t buf[BATCH][RX_SIZE];
};

static int is_v4(const struct sockaddr_storage *a) {
    return a->ss_family == AF_INET || IN6_IS_ADDR_V4MAPPED(&((const struct sockaddr_in6 *)a)->sin6_addr);
}
static int is_any(const struct sockaddr_storage *a) {
    if (a->ss_family == AF_INET) return ((const struct sockaddr_in *)a)->sin_addr.s_addr == htonl(INADDR_ANY);
    return IN6_IS_ADDR_UNSPECIFIED(&((const struct sockaddr_in6 *)a)->sin6_addr);
}

static void put_cmsg(struct msghdr *h, int level, int type, const void *p, size_t n) {
    struct cmsghdr *k = (struct cmsghdr *)(void *)((char *)h->msg_control + h->msg_controllen);
    k->cmsg_level = level;
    k->cmsg_type = type;
    k->cmsg_len = CMSG_LEN(n);
    memcpy(CMSG_DATA(k), p, n);
    h->msg_controllen += CMSG_SPACE(n);
}

/* Which of our addresses it leaves from, when the socket has them all, and its
 * congestion mark. */
static void tx_header(quic_ep *ep, tx_batch *b, int i, struct msghdr *h, struct iovec *iov, control *ctl) {
    mq_path_t *p = &b->m[i].path;
    *iov = (struct iovec){b->buf[i], b->m[i].len};
    memset(h, 0, sizeof *h);
    memset(ctl, 0, sizeof *ctl);
    h->msg_iov = iov;
    h->msg_iovlen = 1;
    if (!ep->client) { h->msg_name = &p->remote; h->msg_namelen = p->remote_len; }
    h->msg_control = ctl;
    if (ep->wildcard && !is_any(&p->local)) {
        if (p->local.ss_family == AF_INET) {
            struct in_pktinfo pi;
            memset(&pi, 0, sizeof pi);
            pi.ipi_spec_dst = ((struct sockaddr_in *)&p->local)->sin_addr;
            put_cmsg(h, IPPROTO_IP, IP_PKTINFO, &pi, sizeof pi);
        } else {
            struct in6_pktinfo pi;
            memset(&pi, 0, sizeof pi);
            pi.ipi6_addr = ((struct sockaddr_in6 *)&p->local)->sin6_addr;
            if (IN6_IS_ADDR_LINKLOCAL(&pi.ipi6_addr)) pi.ipi6_ifindex = ((struct sockaddr_in6 *)&p->remote)->sin6_scope_id;
            put_cmsg(h, IPPROTO_IPV6, IPV6_PKTINFO, &pi, sizeof pi);
        }
    }
    if (b->m[i].ecn && !atomic_load_explicit(&ep->no_ecn, memory_order_relaxed)) {
        int tos = b->m[i].ecn;
        if (is_v4(&p->remote)) put_cmsg(h, IPPROTO_IP, IP_TOS, &tos, sizeof tos);
        else put_cmsg(h, IPPROTO_IPV6, IPV6_TCLASS, &tos, sizeof tos);
    }
    if (h->msg_controllen == 0) h->msg_control = NULL;
}

/* Send them all.  What the network will not take is lost, as it could be
 * anywhere on its way: the engine sends again what matters.  May park; no lock
 * is held. */
__attribute__((noinline))
static void tx_send(quic_ep *ep, tx_batch *b) {
    struct iovec iov[BATCH];
    control ctl[BATCH];
#if defined(__linux__)
    struct mmsghdr mm[BATCH];
#else
    struct { struct msghdr msg_hdr; } mm[BATCH];
#endif
    int retried = 0;
    for (int i = 0; i < b->n;) {
        for (int k = i; k < b->n; k++) tx_header(ep, b, k, &mm[k].msg_hdr, &iov[k], &ctl[k]);
#if defined(__linux__)
        int r = sendmmsg(ep->fd, mm + i, (unsigned)(b->n - i), MSG_DONTWAIT);
#else
        int r = 0;
        while (i + r < b->n && sendmsg(ep->fd, &mm[i + r].msg_hdr, MSG_DONTWAIT) >= 0) r++;
        if (r == 0) r = -1;
#endif
        if (r > 0) { i += r; retried = 0; continue; }
        int e = march_errno_now();
        if (e == EINTR) continue;
        if (e == EAGAIN || e == EWOULDBLOCK || e == ENOBUFS) {
            /* A socket with a full interface queue behind it may call itself
             * writable, so wait once for each datagram and no longer. */
            if (retried++ || march_sched_wait_fd(ep->fd, 1, march_now_ms() + TX_WAIT_MS) != MARCH_FDWAIT_READY) return;
            continue;
        }
        if (e == EINVAL && b->m[i].ecn && !atomic_exchange(&ep->no_ecn, 1)) continue;
        /* An ICMP error of an earlier datagram is told once, and then gone. */
        if (e == ECONNREFUSED && !retried++) continue;
        i++;                                 /* too large for this path, or no route */
        retried = 0;
    }
}

static int rx_receive(quic_ep *ep) {
    struct rx *x = ep->rx;
    for (int i = 0; i < BATCH; i++) {
        x->iov[i] = (struct iovec){x->buf[i], RX_SIZE};
        struct msghdr *h = &x->mm[i].msg_hdr;
        memset(h, 0, sizeof *h);
        h->msg_name = &x->from[i];
        h->msg_namelen = sizeof x->from[i];
        h->msg_iov = &x->iov[i];
        h->msg_iovlen = 1;
        h->msg_control = &x->ctl[i];
        h->msg_controllen = sizeof x->ctl[i];
    }
    for (int tries = 0;;) {
#if defined(__linux__)
        int n = recvmmsg(ep->fd, x->mm, BATCH, MSG_DONTWAIT, NULL);
#else
        int n = 0;
        ssize_t k = 0;
        while (n < BATCH && (k = recvmsg(ep->fd, &x->mm[n].msg_hdr, MSG_DONTWAIT)) >= 0) x->mm[n++].msg_len = (unsigned)k;
        if (n == 0) n = -1;
#endif
        if (n > 0) return n;
        int e = march_errno_now();
        /* Otherwise an ICMP error, which anyone can forge: the engine's own
         * timers decide. */
        if (e == EAGAIN || e == EWOULDBLOCK || ++tries > BATCH) return 0;
    }
}

static void rx_path(quic_ep *ep, int i, mq_path_t *path, uint8_t *ecn) {
    struct msghdr *h = &ep->rx->mm[i].msg_hdr;
    memset(path, 0, sizeof *path);
    path->local = ep->local;
    path->local_len = ep->local_len;
    *ecn = 0;
    if (ep->client) { path->remote = ep->peer; path->remote_len = ep->local_len; }
    else { path->remote = ep->rx->from[i]; path->remote_len = h->msg_namelen; }
    for (struct cmsghdr *k = CMSG_FIRSTHDR(h); k; k = CMSG_NXTHDR(h, k)) {
        if (k->cmsg_level == IPPROTO_IP && k->cmsg_type == IP_PKTINFO && ep->wildcard && ep->local.ss_family == AF_INET) {
            struct in_pktinfo pi;
            memcpy(&pi, CMSG_DATA(k), sizeof pi);
            ((struct sockaddr_in *)&path->local)->sin_addr = pi.ipi_addr;
        } else if (k->cmsg_level == IPPROTO_IPV6 && k->cmsg_type == IPV6_PKTINFO && ep->wildcard) {
            struct in6_pktinfo pi;
            memcpy(&pi, CMSG_DATA(k), sizeof pi);
            ((struct sockaddr_in6 *)&path->local)->sin6_addr = pi.ipi6_addr;
        } else if (k->cmsg_level == IPPROTO_IP && (k->cmsg_type == IP_TOS || k->cmsg_type == IP_RECVTOS)) {
            *ecn = *(uint8_t *)CMSG_DATA(k) & 3;
        } else if (k->cmsg_level == IPPROTO_IPV6 && k->cmsg_type == IPV6_TCLASS) {
            int t;
            memcpy(&t, CMSG_DATA(k), sizeof t);
            *ecn = (uint8_t)(t & 3);
        }
    }
}

/* ── Connections ──────────────────────────────────────────────────────── */

static void set_end(quic_conn *qc) {
    const char *reason = NULL;
    qerr *e = &qc->end;
    qc->why = mq_conn_closed(qc->c, &e->code, &reason);
    int before = !qc->connected;
    long bad = before && qc->ep->client && SSL_get_verify_mode(mq_conn_ssl(qc->c)) != SSL_VERIFY_NONE ? SSL_get_verify_result(mq_conn_ssl(qc->c)) : X509_V_OK;
    switch (qc->why) {
    case MQ_CLOSED_PEER:      e->kind = QE_PEER; break;
    case MQ_CLOSED_IDLE:      e->kind = QE_IDLE; break;
    case MQ_CLOSED_TRANSPORT: e->kind = QE_TRANSPORT; break;
    case MQ_CLOSED_RESET:     e->kind = QE_TRANSPORT; reason = "the peer has forgotten this connection"; break;
    case MQ_CLOSED_HANDSHAKE: e->kind = QE_HANDSHAKE; reason = "no answer in time"; break;
    default:                  e->kind = QE_CLOSED; reason = ""; break;
    }
    if (before && e->kind != QE_CLOSED) {
        if (e->kind == QE_IDLE) reason = "no answer in time";
        e->kind = QE_HANDSHAKE;
    }
    if (bad != X509_V_OK) snprintf(e->msg, sizeof e->msg, "certificate refused: %s", X509_verify_cert_error_string(bad));
    else if (before && (!reason || !*reason)) snprintf(e->msg, sizeof e->msg, "refused with error 0x%llx", (unsigned long long)e->code);
    else snprintf(e->msg, sizeof e->msg, "%s", reason ? reason : "");
    e->len = strlen(e->msg);
}

static quic_stream *stream_new(quic_conn *qc, int64_t id, int refs) {
    quic_stream *s = calloc(1, sizeof *s);
    if (!s) { fputs("march: out of memory (QUIC stream)\n", stderr); abort(); }
    s->qc = qc;
    s->id = id;
    atomic_init(&s->refs, refs);
    s->at = &qc->streams;
    s->next = qc->streams;
    if (s->next) s->next->at = &s->next;
    qc->streams = s;
    (void)mq_stream_set_user(qc->c, id, s);
    return s;
}
static void stream_free(quic_stream *s) {
    if (s->qc->c) (void)mq_stream_set_user(s->qc->c, s->id, NULL);
    *s->at = s->next;
    if (s->next) s->next->at = s->at;
    free(s);
}
static void refuse_stream(quic_conn *qc, int64_t id) {
    (void)mq_stream_stop(qc->c, id, 0);
    (void)mq_stream_reset(qc->c, id, 0);
}
static void drop_arrived(quic_conn *qc) {
    for (int uni = 0; uni < 2; uni++)
        for (quic_stream *s; (s = qc->arrived[uni].head);) {
            qc->arrived[uni].head = s->arrived_next;
            if (qc->c) refuse_stream(qc, s->id);
            stream_free(s);
        }
    qc->arrived[0].tail = &qc->arrived[0].head;
    qc->arrived[1].tail = &qc->arrived[1].head;
}

/* Under qc->mu, with qc->c. */
static void take_events(quic_conn *qc) {
    mq_event_t ev;
    while (mq_conn_event(qc->c, &ev)) {
        quic_stream *s = ev.user;
        switch (ev.kind) {
        case MQ_EV_CONNECTED: {
            const unsigned char *p;
            unsigned n;
            SSL_get0_alpn_selected(mq_conn_ssl(qc->c), &p, &n);
            if (n > 0 && n < sizeof qc->alpn) memcpy(qc->alpn, p, n);
            qc->connected = 1;
            wake_all(&qc->state);
            break;
        }
        case MQ_EV_OPENED: {
            if (qc->users == 0) { refuse_stream(qc, ev.stream); break; }
            int uni = (ev.stream & 2) != 0;
            s = stream_new(qc, ev.stream, 1);
            *qc->arrived[uni].tail = s;
            qc->arrived[uni].tail = &s->arrived_next;
            wake_all(&qc->takers[uni]);
            break;
        }
        case MQ_EV_READABLE: if (s) wake_all(&s->rd); break;
        case MQ_EV_WRITABLE: if (s) wake_all(&s->wr); break;
        case MQ_EV_STOPPED:
            if (s) { s->stopped = 1; s->wr_code = ev.code; wake_all(&s->wr); }
            break;
        case MQ_EV_STREAMS: wake_all(&qc->openers[0]); wake_all(&qc->openers[1]); break;
        case MQ_EV_CLOSED:
            set_end(qc);
            qc->ended = 1;
            wake_all(&qc->state);
            for (int i = 0; i < 2; i++) { wake_all(&qc->openers[i]); wake_all(&qc->takers[i]); }
            for (s = qc->streams; s; s = s->next) { wake_all(&s->rd); wake_all(&s->wr); }
            break;
        case MQ_EV_NONE: break;
        }
    }
}

/* Under qc->mu, which it lets go of to send.  One thread at a time sends for a
 * connection, so its datagrams stay in order; what others add meanwhile, it
 * sends for them. */
static void flush_conn(quic_conn *qc, int driver) {
    if (qc->flushing) { qc->reflush = 1; return; }
    tx_batch *b = NULL;
    qc->flushing = 1;
    for (;;) {
        qc->reflush = 0;
        if (!qc->c) break;
        if (!b && !(b = malloc(sizeof *b))) break;
        uint64_t now = march_mono_ns();
        for (b->n = 0; b->n < BATCH; b->n++) {
            b->m[b->n].len = mq_conn_send(qc->c, &b->m[b->n].path, &b->m[b->n].ecn, b->buf[b->n], now);
            if (b->m[b->n].len == 0) break;
        }
        take_events(qc);
        if (b->n == 0) break;
        pthread_mutex_unlock(&qc->mu);
        tx_send(qc->ep, b);
        pthread_mutex_lock(&qc->mu);
        if (b->n < BATCH && !qc->reflush) break;
    }
    free(b);
    qc->flushing = 0;
    if (driver || !qc->c) return;
    if (qc->ended || qc->users == 0) { ask_driver(qc); return; }
    quic_ep *ep = qc->ep;
    if (mq_conn_deadline(qc->c) < atomic_load(&ep->asleep_until)) {
        pthread_mutex_lock(&ep->mu);
        poke(ep);
        pthread_mutex_unlock(&ep->mu);
    }
}

/* [n] handles fewer.  On any thread, so it does not send: the driver will. */
static void conn_unuse(quic_conn *qc, int n) {
    qc->users -= n;
    if (qc->users == 0) drop_arrived(qc);
    if (qc->c) ask_driver(qc);
    pthread_mutex_unlock(&qc->mu);
    while (n-- > 0) conn_unref(qc);
}

/* ── The driver ───────────────────────────────────────────────────────── */

static quic_conn *adopt(quic_ep *ep, mq_conn_t *c) {
    quic_conn *qc = calloc(1, sizeof *qc);
    if (!qc) { fputs("march: out of memory (QUIC connection)\n", stderr); abort(); }
    pthread_mutex_init(&qc->mu, NULL);
    qc->ep = ep;
    atomic_fetch_add(&ep->refs, 1);
    qc->c = c;
    qc->users = 1;
    atomic_init(&qc->refs, 2);               /* the user, and the driver */
    qc->arrived[0].tail = &qc->arrived[0].head;
    qc->arrived[1].tail = &qc->arrived[1].head;
    mq_path_t path;
    mq_conn_path(c, &path);
    qc->remote = path.remote;
    qc->live_at = &ep->live;
    qc->live_next = ep->live;
    if (ep->live) ep->live->live_at = &qc->live_next;
    ep->live = qc;
    pthread_mutex_lock(&ep->mu);
    ep->nlive++;
    pthread_mutex_unlock(&ep->mu);
    mq_conn_set_user(c, qc);
    return qc;
}

static void touch(quic_ep *ep, quic_conn *qc) {
    if (qc->is_touched) return;
    qc->is_touched = 1;
    qc->touched_next = ep->touched;
    ep->touched = qc;
}

static void linger(quic_ep *ep, quic_conn *qc, uint64_t now) {
    if (qc->linger_at) return;
    qc->linger_until = now + LINGER_NS;
    qc->linger_at = ep->linger_tail;
    qc->linger_next = NULL;
    *ep->linger_tail = qc;
    ep->linger_tail = &qc->linger_next;
}
static void linger_end(quic_ep *ep, quic_conn *qc) {
    if (!qc->linger_at) return;
    *qc->linger_at = qc->linger_next;
    if (qc->linger_next) qc->linger_next->linger_at = qc->linger_at;
    else ep->linger_tail = qc->linger_at;
    qc->linger_at = NULL;
}

/* Under ep->mu. */
static void unqueue(quic_ep *ep, quic_conn *qc) {
    *qc->queue_at = qc->queue_next;
    if (qc->queue_next) qc->queue_next->queue_at = qc->queue_at;
    else ep->queue_tail = qc->queue_at;
    qc->queue_at = NULL;
}

/* It ended before anyone accepted it.  Forget it, or a peer that connects and
 * leaves could fill the queue; if it left streams to read, wait a while first.
 * Under qc->mu.  True when the queue's reference is now the caller's to drop. */
static int forget_queued(quic_ep *ep, quic_conn *qc, uint64_t now) {
    int streams = qc->arrived[0].head || qc->arrived[1].head;
    int keep = streams && !(qc->linger_at && now >= qc->linger_until);
    pthread_mutex_lock(&ep->mu);
    int queued = qc->queue_at != NULL;
    if (queued && !keep) unqueue(ep, qc);
    pthread_mutex_unlock(&ep->mu);
    if (!queued) return 0;
    if (keep) { linger(ep, qc, now); return 0; }
    if (--qc->users == 0) drop_arrived(qc);
    return 1;
}

static void service(quic_ep *ep, quic_conn *qc, int kill) {
    mq_conn_t *over = NULL;
    int forgot = 0;
    uint64_t now = march_mono_ns();
    pthread_mutex_lock(&qc->mu);
    if (qc->c) {
        take_events(qc);
        if (qc->users == 0 && !qc->ended) {
            linger(ep, qc, now);
            if (mq_conn_streams(qc->c) == 0 || now >= qc->linger_until) kill = 1;
        }
        if (kill && !qc->ended) {
            mq_conn_close(qc->c, 0, "", 0, now);
            take_events(qc);
        }
        flush_conn(qc, 1);
        if (qc->ended && qc->users > 0) forgot = forget_queued(ep, qc, now);
        if (qc->users > 0 && now >= qc->linger_until) linger_end(ep, qc);    /* taken after all */
        if (qc->ended && !qc->flushing && (kill || qc->users == 0 || mq_conn_streams(qc->c) == 0)) {
            over = qc->c;
            mq_conn_stats(over, &qc->stats);
            qc->c = NULL;
        } else {
            mq_path_t path;
            mq_conn_path(qc->c, &path);
            qc->remote = path.remote;
        }
    }
    pthread_mutex_unlock(&qc->mu);
    if (forgot) conn_unref(qc);              /* the driver has its own */
    if (!over) return;
    mq_conn_free(over, now);
    *qc->live_at = qc->live_next;
    if (qc->live_next) qc->live_next->live_at = qc->live_at;
    linger_end(ep, qc);
    pthread_mutex_lock(&ep->mu);
    if (--ep->nlive == 0) wake_all(&ep->leaving);
    pthread_mutex_unlock(&ep->mu);
    conn_unref(qc);
}

/* What the engine returned from feed or tick. */
static void attend(quic_ep *ep, mq_conn_t *c, tx_batch *b) {
    quic_conn *qc = mq_conn_user(c);
    if (qc) { touch(ep, qc); return; }
    do {                                     /* a handshake: ours alone, and it may be gone at the next call */
        uint64_t now = march_mono_ns();
        for (b->n = 0; b->n < BATCH; b->n++)
            if (!(b->m[b->n].len = mq_conn_send(c, &b->m[b->n].path, &b->m[b->n].ecn, b->buf[b->n], now))) break;
        tx_send(ep, b);
    } while (b->n == BATCH);
}

static void accept_new(quic_ep *ep) {
    for (mq_conn_t *c; (c = mq_accept(ep->mq));) {
        quic_conn *qc = adopt(ep, c);
        touch(ep, qc);
        pthread_mutex_lock(&qc->mu);
        take_events(qc);                     /* whoever accepts it may ask for its protocol at once */
        pthread_mutex_unlock(&qc->mu);
        pthread_mutex_lock(&ep->mu);
        qc->queue_next = NULL;
        qc->queue_at = ep->queue_tail;
        *ep->queue_tail = qc;
        ep->queue_tail = &qc->queue_next;
        wake_all(&ep->acceptors);
        pthread_mutex_unlock(&ep->mu);
    }
}

/* No scheduler thread is held while it waits. */
__attribute__((noinline))
static void driver_main(void *arg) {
    quic_ep *ep = arg;
    tx_batch *b = malloc(sizeof *b);
    if (!b) { fputs("march: out of memory (QUIC driver)\n", stderr); abort(); }
    int stop = 0, refusing = 0;
    for (;;) {
        int got = rx_receive(ep);
        uint64_t now = march_mono_ns();
        mq_conn_t *c;
        for (int i = 0; i < got; i++) {
            mq_path_t path;
            uint8_t ecn;
            if (ep->rx->mm[i].msg_hdr.msg_flags & MSG_TRUNC) continue;
            rx_path(ep, i, &path, &ecn);
            if ((c = mq_feed(ep->mq, &path, ecn, ep->rx->buf[i], ep->rx->mm[i].msg_len, now))) attend(ep, c, b);
        }
        accept_new(ep);
        while ((c = mq_tick(ep->mq, march_mono_ns()))) attend(ep, c, b);
        do {
            for (b->n = 0; b->n < BATCH; b->n++) {
                b->m[b->n].ecn = 0;
                if (!(b->m[b->n].len = mq_endpoint_send(ep->mq, &b->m[b->n].path, b->buf[b->n]))) break;
            }
            tx_send(ep, b);
        } while (b->n == BATCH);

        pthread_mutex_lock(&ep->mu);
        quic_conn *look = ep->look, *queued = NULL;
        ep->look = NULL;
        /* It can be listed again from here on; we work from our own links. */
        for (quic_conn *q = look; q; q = q->look_next) { q->seen_next = q->look_next; q->listed = 0; }
        int closing = ep->closing || stop, kill = ep->kill || stop;
        if (closing) {
            queued = ep->queue_head;
            ep->queue_head = NULL;
            ep->queue_tail = &ep->queue_head;
            for (quic_conn *q = queued; q; q = q->queue_next) q->queue_at = NULL;
        }
        pthread_mutex_unlock(&ep->mu);
        if (closing && !refusing) { mq_endpoint_refuse(ep->mq); refusing = 1; }
        for (quic_conn *q = queued, *next; q; q = next) {                /* nobody will take them */
            next = q->queue_next;
            pthread_mutex_lock(&q->mu);
            conn_unuse(q, 1);
        }
        for (quic_conn *q = look; q; q = q->seen_next) touch(ep, q);
        now = march_mono_ns();
        for (quic_conn *q = ep->linger_head; q && q->linger_until <= now; q = q->linger_next) touch(ep, q);
        if (kill) for (quic_conn *q = ep->live; q; q = q->live_next) touch(ep, q);
        for (quic_conn *q; (q = ep->touched);) {
            ep->touched = q->touched_next;
            q->is_touched = 0;
            service(ep, q, kill);
        }
        for (quic_conn *q = look, *next; q; q = next) { next = q->seen_next; conn_unref(q); }

        pthread_mutex_lock(&ep->mu);
        int idle = !ep->look && (ep->closing == refusing || stop) && (ep->kill ? kill : 1);
        int over = idle && ep->nlive == 0 && refusing && !ep->queue_head;
        if (idle) atomic_store(&ep->asleep_until, MQ_NEVER);
        pthread_mutex_unlock(&ep->mu);
        if (over && !kill) {
            mq_endpoint_stats_t st;
            mq_endpoint_stats(ep->mq, &st);
            over = st.conns == 0;            /* late packets still need an answer */
        }
        if (over) break;
        if (got == BATCH || !idle) { march_sched_yield(); continue; }

        uint64_t until = mq_endpoint_deadline(ep->mq);
        if (ep->linger_head && ep->linger_head->linger_until < until) until = ep->linger_head->linger_until;
        /* A thread that brings a deadline forward compares it with asleep_until
         * afterwards; we publish first and read the deadline again.  One of the
         * two sees the other. */
        uint64_t expect = MQ_NEVER;
        int poked = !atomic_compare_exchange_strong(&ep->asleep_until, &expect, until);
        int woken = 0;
        if (!poked && until > march_mono_ns() && mq_endpoint_deadline(ep->mq) >= until) {
            int fds[2] = {ep->fd, ep->wake_rd};
            int64_t ms = until == MQ_NEVER ? 0 : (int64_t)((until + MQ_MS - 1) / MQ_MS);
            woken = march_sched_wait_fds_or_stop(fds, 2, ms);
            if (woken == MARCH_FDWAIT_ERROR && march_errno_now() == ECANCELED) stop = 1;
        }
        if (atomic_exchange(&ep->asleep_until, 0) == 0 || woken == 2) {
            uint64_t eaten = 0;
            while (read(ep->wake_rd, &eaten, sizeof eaten) > 0) {}
        }
        if (stop) march_sched_yield();
    }
    free(b);
    mq_endpoint_free(ep->mq);
    pthread_mutex_lock(&ep->mu);
    ep->dead = 1;
    close(ep->fd);
    close(ep->wake_rd);
    if (ep->wake_wr != ep->wake_rd) close(ep->wake_wr);
    wake_all(&ep->leaving);
    wake_all(&ep->acceptors);
    pthread_mutex_unlock(&ep->mu);
    free(ep->rx);
    ep_unref(ep);
}

/* ── Opening ──────────────────────────────────────────────────────────── */

static int list_is_cons(void *l) { return IS_HEAP_PTR(l) && ((march_hdr *)l)->tag == 1; }
static void *list_head(void *l)  { return *(void **)((char *)l + 16); }
static void *list_tail(void *l)  { return *(void **)((char *)l + 24); }

/* Protocol names in TLS's form.  NULL: none, or one that does not fit. */
static unsigned char *alpn_wire(void *list, unsigned *len) {
    size_t n = 0;
    for (void *l = list; list_is_cons(l); l = list_tail(l)) {
        int64_t k = ((march_string *)list_head(l))->len;
        if (k < 1 || k > 255) return NULL;
        n += 1 + (size_t)k;
    }
    unsigned char *p = n > 0 && n < 65536 ? malloc(n) : NULL, *o = p;
    if (!p) return NULL;
    for (void *l = list; list_is_cons(l); l = list_tail(l)) {
        march_string *s = list_head(l);
        *o++ = (unsigned char)s->len;
        memcpy(o, s->data, (size_t)s->len);
        o += s->len;
    }
    *len = (unsigned)n;
    return p;
}
static int choose_alpn(SSL *ssl, const unsigned char **out, unsigned char *outlen,
                       const unsigned char *in, unsigned inlen, void *arg) {
    (void)ssl;
    quic_ep *ep = arg;
    return SSL_select_next_proto((unsigned char **)out, outlen, ep->alpn, ep->alpn_len, in, inlen) == OPENSSL_NPN_NEGOTIATED
               ? SSL_TLSEXT_ERR_OK : SSL_TLSEXT_ERR_ALERT_FATAL;
}

/* stdlib/quic.march's options_list, in its order. */
static int read_options(void *list, mq_config_t *g, char *err, size_t errlen) {
    /* In the order of Quic.options.  2^40 is far below what ngtcp2 can count. */
    static const struct { const char *name; int64_t min, max; } opt[9] = {
        {"idle_ms", 0, INT32_MAX}, {"handshake_ms", 1, INT32_MAX},
        {"max_streams_bi", 0, INT32_MAX}, {"max_streams_uni", 0, INT32_MAX},
        {"stream_window", 1, 1LL << 40}, {"conn_window", 1, 1LL << 40}, {"send_buffer", 1, 1LL << 40},
        {"max_connections", 1, INT32_MAX}, {"max_buffered", 1, 1LL << 40}};
    int64_t v[9] = {0};
    int n = 0;
    for (void *l = list; list_is_cons(l) && n < 9; l = list_tail(l)) v[n++] = (int64_t)(intptr_t)list_head(l) >> 1;
    for (n = 0; n < 9; n++)
        if (v[n] < opt[n].min || v[n] > opt[n].max) {
            snprintf(err, errlen, "%s is %lld, and must be from %lld to %lld", opt[n].name,
                     (long long)v[n], (long long)opt[n].min, (long long)opt[n].max);
            return -1;
        }
    g->idle_timeout = (uint64_t)v[0] * MQ_MS;
    g->handshake_timeout = (uint64_t)v[1] * MQ_MS;
    g->max_streams_bidi = (uint32_t)v[2];
    g->max_streams_uni = (uint32_t)v[3];
    g->stream_window = (uint64_t)v[4];
    g->conn_window = (uint64_t)v[5];
    g->max_send_buffer = (size_t)v[6];
    g->max_conns = (uint32_t)v[7];
    g->max_buffered = (size_t)v[8];
    return 0;
}

static void set_buffer(int fd, int force, int opt) {
    int v = SOCK_BUF;
#if defined(__linux__)
    if (setsockopt(fd, SOL_SOCKET, force, &v, sizeof v) == 0) return;   /* past rmem_max, when allowed */
#else
    (void)force;
#endif
    for (; v >= 65536; v /= 2) if (setsockopt(fd, SOL_SOCKET, opt, &v, sizeof v) == 0) return;
}
static void set_on(int fd, int level, int opt) { int one = 1; (void)setsockopt(fd, level, opt, &one, sizeof one); }

/* -1 with errno. */
static int open_socket(const struct addrinfo *ai) {
#if defined(__linux__)
    int fd = socket(ai->ai_family, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int probe = IP_PMTUDISC_PROBE;           /* never fragment; the engine finds the size */
    (void)setsockopt(fd, IPPROTO_IP, IP_MTU_DISCOVER, &probe, sizeof probe);
    if (ai->ai_family == AF_INET6) {
        probe = IPV6_PMTUDISC_PROBE;
        (void)setsockopt(fd, IPPROTO_IPV6, IPV6_MTU_DISCOVER, &probe, sizeof probe);
    }
    set_buffer(fd, SO_RCVBUFFORCE, SO_RCVBUF);
    set_buffer(fd, SO_SNDBUFFORCE, SO_SNDBUF);
#else
    int fd = socket(ai->ai_family, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    fcntl(fd, F_SETFD, FD_CLOEXEC);
#  ifdef IP_DONTFRAG
    set_on(fd, IPPROTO_IP, IP_DONTFRAG);
#  endif
#  ifdef IPV6_DONTFRAG
    if (ai->ai_family == AF_INET6) set_on(fd, IPPROTO_IPV6, IPV6_DONTFRAG);
#  endif
    set_buffer(fd, 0, SO_RCVBUF);
    set_buffer(fd, 0, SO_SNDBUF);
#endif
    set_on(fd, IPPROTO_IP, IP_RECVTOS);
    if (ai->ai_family == AF_INET6) {
        int off = 0;
        (void)setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof off);
        set_on(fd, IPPROTO_IPV6, IPV6_RECVTCLASS);
        set_on(fd, IPPROTO_IPV6, IPV6_RECVPKTINFO);
    } else {
        set_on(fd, IPPROTO_IP, IP_PKTINFO);
    }
    return fd;
}

static int open_wake(quic_ep *ep) {
#if defined(__linux__)
    ep->wake_rd = ep->wake_wr = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    return ep->wake_rd < 0 ? -1 : 0;
#else
    int p[2];
    if (pipe(p) != 0) return -1;
    for (int i = 0; i < 2; i++) { fcntl(p[i], F_SETFL, O_NONBLOCK); fcntl(p[i], F_SETFD, FD_CLOEXEC); }
    ep->wake_rd = p[0];
    ep->wake_wr = p[1];
    return 0;
#endif
}

/* An endpoint before its driver runs; [err] says why there is none. */
static quic_ep *ep_new(int client, void *alpn, char *err, size_t errlen) {
    quic_ep *ep = calloc(1, sizeof *ep);
    if (!ep) { snprintf(err, errlen, "out of memory"); return NULL; }
    pthread_mutex_init(&ep->mu, NULL);
    pthread_mutex_init(&ep->leaf, NULL);
    atomic_init(&ep->refs, 1);
    ep->client = client;
    ep->fd = ep->wake_rd = ep->wake_wr = -1;
    ep->queue_tail = &ep->queue_head;
    ep->linger_tail = &ep->linger_head;
    ep->rx = malloc(sizeof *ep->rx);
    ep->alpn = alpn_wire(alpn, &ep->alpn_len);
    if (!ep->rx) snprintf(err, errlen, "out of memory");
    else if (!ep->alpn) snprintf(err, errlen, "the config needs at least one protocol name (ALPN) of 1 to 255 bytes");
    else return ep;
    free(ep->rx);
    ep_unref(ep);
    return NULL;
}
/* One whose driver never ran. */
static void ep_discard(quic_ep *ep) {
    if (ep->mq) mq_endpoint_free(ep->mq);
    if (ep->fd >= 0) close(ep->fd);
    if (ep->wake_rd >= 0) close(ep->wake_rd);
    if (ep->wake_wr >= 0 && ep->wake_wr != ep->wake_rd) close(ep->wake_wr);
    free(ep->rx);
    ep_unref(ep);
}

static int port_of(const struct sockaddr_storage *a) {
    return ntohs(a->ss_family == AF_INET ? ((const struct sockaddr_in *)a)->sin_port
                                         : ((const struct sockaddr_in6 *)a)->sin6_port);
}

/* Look [host] up, then bind to it or connect to it.  0, or -1 with [err]. */
static int ep_socket(quic_ep *ep, void *host_str, int64_t port, char *err, size_t errlen) {
    march_string *h = host_str;
    char host[256], service_name[16];
    if (h->len >= (int64_t)sizeof host || memchr(h->data, 0, (size_t)h->len)) { snprintf(err, errlen, "not a host name"); return -1; }
    memcpy(host, h->data, (size_t)h->len);
    host[h->len] = 0;
    if (port < 0 || port > 65535) { snprintf(err, errlen, "port out of range"); return -1; }
    snprintf(service_name, sizeof service_name, "%d", (int)port);
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;
    if (!ep->client) hints.ai_flags = AI_PASSIVE;
    if (!host[0]) {
        if (ep->client) { snprintf(err, errlen, "no host"); return -1; }
        snprintf(host, sizeof host, "0.0.0.0");
    }
    int rc = march_sched_getaddrinfo(host, service_name, &hints, &res);
    if (rc != 0 || !res) { snprintf(err, errlen, "%s", gai_strerror(rc)); return -1; }
    struct addrinfo *ai = res;
    /* Both ends prefer IPv4, so that "localhost" names one address. */
    for (struct addrinfo *a = res; a; a = a->ai_next) if (a->ai_family == AF_INET) { ai = a; break; }
    const char *what = "socket";
    ep->fd = open_socket(ai);
    ep->local_len = sizeof ep->local;
    int ok = ep->fd >= 0 && open_wake(ep) == 0;
    if (ok) {
        what = ep->client ? "connect" : "bind";
        ok = (ep->client ? connect(ep->fd, ai->ai_addr, ai->ai_addrlen) : bind(ep->fd, ai->ai_addr, ai->ai_addrlen)) == 0
             && getsockname(ep->fd, (struct sockaddr *)&ep->local, &ep->local_len) == 0;
    }
    if (!ok) snprintf(err, errlen, "%s: %s", what, strerror(march_errno_now()));
    else {
        ep->port = port_of(&ep->local);
        ep->wildcard = !ep->client && is_any(&ep->local);
        if (ep->client) memcpy(&ep->peer, ai->ai_addr, ai->ai_addrlen);
    }
    freeaddrinfo(res);
    return ok ? 0 : -1;
}

static int ep_engine(quic_ep *ep, void *options, char *err, size_t errlen) {
    mq_config_t g;
    snprintf(err, errlen, "cannot start the QUIC engine");
    if (mq_config_default(&g) != 0 || read_options(options, &g, err, errlen) != 0) return -1;
    g.server_ctx = ep->client ? NULL : ep->ctx;
    g.lock = leaf_lock; g.unlock = leaf_unlock;
    g.conn_lock = engine_lock; g.conn_unlock = engine_unlock;
    g.ud = ep;
    ep->mq = mq_endpoint_new(&g);
    return ep->mq ? 0 : -1;
}

/* The driver gets its own reference. */
static int ep_start(quic_ep *ep) {
    atomic_fetch_add(&ep->refs, 1);
    if (march_sched_spawn_daemon_unpinned(driver_main, ep)) return 0;
    atomic_fetch_sub(&ep->refs, 1);
    return -1;
}

static char *read_file(void *path_str, size_t *n, char *err, size_t errlen) {
    march_string *p = path_str;
    char path[4096];
    if (p->len >= (int64_t)sizeof path) { snprintf(err, errlen, "path too long"); return NULL; }
    memcpy(path, p->data, (size_t)p->len);
    path[p->len] = 0;
    FILE *f = fopen(path, "rb");
    char *b = f ? malloc(1 << 20) : NULL;
    *n = b ? fread(b, 1, 1 << 20, f) : 0;
    if (!f || !b || ferror(f) || !feof(f)) {
        snprintf(err, errlen, "cannot read %.200s: %s", path, f ? "not a PEM file" : strerror(errno));
        free(b);
        b = NULL;
    }
    if (f) fclose(f);
    return b;
}

static int server_ctx(quic_ep *ep, void *cert, void *key, int files, char *err, size_t errlen) {
    march_string *cs = cert, *ks = key;
    const char *c = cs->data, *k = ks->data;
    size_t cn = (size_t)cs->len, kn = (size_t)ks->len;
    char *cf = NULL, *kf = NULL;
    int rc = -1;
    if (files) {
        if (!(cf = read_file(cert, &cn, err, errlen)) || !(kf = read_file(key, &kn, err, errlen))) goto done;
        c = cf; k = kf;
    }
    if (mts_ctx_from_pem(c, cn, k, kn, 0, &ep->ctx, err, errlen) != 0) goto done;
    SSL_CTX_set_min_proto_version(ep->ctx, TLS1_3_VERSION);
    SSL_CTX_set_alpn_select_cb(ep->ctx, choose_alpn, ep);
    rc = 0;
done:
    free(cf);
    if (kf) { OPENSSL_cleanse(kf, kn); free(kf); }
    return rc;
}

/* How the server is trusted: stdlib/quic.march's trust_mode. */
enum { TRUST_SYSTEM, TRUST_FILE, TRUST_PEM, TRUST_ANYONE };
static int client_ctx(quic_ep *ep, int64_t mode, void *trust, char *err, size_t errlen) {
    SSL_CTX *x = ep->ctx = SSL_CTX_new(TLS_client_method());
    if (!x) { snprintf(err, errlen, "cannot create a TLS context"); return -1; }
    SSL_CTX_set_min_proto_version(x, TLS1_3_VERSION);
    if (SSL_CTX_set1_groups_list(x, MARCH_TLS_PQ_GROUPS) != 1) ERR_clear_error();
    SSL_CTX_set_verify(x, mode == TRUST_ANYONE ? SSL_VERIFY_NONE : SSL_VERIFY_PEER, NULL);
    if (mode == TRUST_SYSTEM) (void)SSL_CTX_set_default_verify_paths(x);
    if (mode != TRUST_FILE && mode != TRUST_PEM) return 0;
    march_string *t = trust;
    size_t n = (size_t)t->len;
    char *file = mode == TRUST_FILE ? read_file(trust, &n, err, errlen) : NULL;
    if (mode == TRUST_FILE && !file) return -1;
    BIO *in = BIO_new_mem_buf(file ? file : t->data, (int)n);
    int added = 0;
    for (X509 *cert; in && (cert = PEM_read_bio_X509(in, NULL, NULL, NULL)); X509_free(cert))
        added += X509_STORE_add_cert(SSL_CTX_get_cert_store(x), cert) == 1;
    ERR_clear_error();                       /* the end of the text */
    BIO_free(in);
    free(file);
    if (added == 0) snprintf(err, errlen, "no certificate found in the trusted PEM");
    return added > 0 ? 0 : -1;
}

/* ── Builtins: endpoints ──────────────────────────────────────────────── */

void *march_quic_listen(void *host, int64_t port, void *cert, void *key, int64_t files, void *alpn, void *options) {
    char err[256] = "";
    quic_ep *ep = ep_new(0, alpn, err, sizeof err);
    if (!ep) return err_text(QE_OPEN, err);
    if (server_ctx(ep, cert, key, files != 0, err, sizeof err) != 0 ||
        ep_socket(ep, host, port, err, sizeof err) != 0) {
        ep_discard(ep);
        return err_text(QE_OPEN, err);
    }
    if (ep_engine(ep, options, err, sizeof err) != 0 || ep_start(ep) != 0) {
        ep_discard(ep);
        return err_text(QE_OPEN, err);
    }
    return ok_int((int64_t)(intptr_t)ep);
}

static SSL *client_ssl(quic_ep *ep, void *host_str) {
    march_string *h = host_str;              /* ep_socket has checked it */
    char host[256];
    memcpy(host, h->data, (size_t)h->len);
    host[h->len] = 0;
    unsigned char ip[16];
    int literal = inet_pton(AF_INET, host, ip) == 1 || inet_pton(AF_INET6, host, ip) == 1;
    SSL *ssl = SSL_new(ep->ctx);
    if (!ssl) return NULL;
    int ok = SSL_set_alpn_protos(ssl, ep->alpn, ep->alpn_len) == 0;
    if (literal) ok = ok && X509_VERIFY_PARAM_set1_ip_asc(SSL_get0_param(ssl), host) == 1;
    else ok = ok && SSL_set_tlsext_host_name(ssl, host) == 1 && SSL_set1_host(ssl, host) == 1;
    if (ok) return ssl;
    SSL_free(ssl);
    ERR_clear_error();
    return NULL;
}

void *march_quic_connect(void *host, int64_t port, int64_t trust_mode, void *trust, void *alpn, void *options) {
    char err[256] = "cannot start the connection";
    mq_path_t path;
    memset(&path, 0, sizeof path);
    quic_ep *ep = ep_new(1, alpn, err, sizeof err);
    if (!ep) return err_text(QE_OPEN, err);
    SSL *ssl;
    mq_conn_t *c = NULL;
    if (client_ctx(ep, trust_mode, trust, err, sizeof err) == 0 &&
        ep_socket(ep, host, port, err, sizeof err) == 0 &&
        ep_engine(ep, options, err, sizeof err) == 0 && (ssl = client_ssl(ep, host))) {
        path.local = ep->local;
        path.remote = ep->peer;
        path.local_len = path.remote_len = ep->local_len;
        c = mq_connect(ep->mq, ssl, &path, march_mono_ns());
    }
    if (!c) { ep_discard(ep); return err_text(QE_OPEN, err); }
    quic_conn *qc = adopt(ep, c);
    ep->closing = 1;                         /* it has no handle, and ends with its connection */
    touch(ep, qc);
    if (ep_start(ep) != 0) {
        mq_conn_set_user(c, NULL);
        conn_unref(qc);
        conn_unref(qc);
        ep_discard(ep);
        return err_text(QE_OPEN, err);
    }
    ep_unref(ep);                            /* ours; the connection has one */
    pthread_mutex_lock(&qc->mu);
    while (!qc->connected && !qc->ended) (void)wait_on(&qc->mu, &qc->state, FOREVER);
    if (qc->connected) {
        pthread_mutex_unlock(&qc->mu);
        return ok_int((int64_t)(intptr_t)qc);
    }
    qerr e = qc->end;
    conn_unuse(qc, 1);
    return err_of(&e);
}

void *march_quic_accept(int64_t raw, int64_t timeout_ms) {
    quic_ep *ep = (quic_ep *)(intptr_t)raw;
    int64_t deadline = deadline_of(timeout_ms);
    pthread_mutex_lock(&ep->mu);
    for (;;) {
        quic_conn *qc = ep->closing || ep->dead ? NULL : ep->queue_head;
        if (qc) {
            unqueue(ep, qc);
            pthread_mutex_unlock(&ep->mu);
            pthread_mutex_lock(&qc->mu);
            /* One that has ended counts while it left something to read. */
            if (!qc->ended || qc->arrived[0].head || qc->arrived[1].head) {
                pthread_mutex_unlock(&qc->mu);
                return ok_int((int64_t)(intptr_t)qc);
            }
            conn_unuse(qc, 1);
            pthread_mutex_lock(&ep->mu);
            continue;
        }
        int closed = ep->closing || ep->dead;
        if (closed || !wait_on(&ep->mu, &ep->acceptors, deadline)) {
            pthread_mutex_unlock(&ep->mu);
            return err_text(closed ? QE_CLOSED : QE_TIMEOUT, "");
        }
    }
}

int64_t march_quic_local_port(int64_t raw) { return ((quic_ep *)(intptr_t)raw)->port; }

/* Under ep->mu. */
static void ep_refuse(quic_ep *ep) {
    ep->closing = 1;
    wake_all(&ep->acceptors);
    poke(ep);
}

void march_quic_close_endpoint(int64_t raw, int64_t drain_ms) {
    quic_ep *ep = (quic_ep *)(intptr_t)raw;
    int64_t deadline = deadline_of(drain_ms);
    pthread_mutex_lock(&ep->mu);
    ep_refuse(ep);
    while (!ep->dead && ep->nlive > 0 && wait_on(&ep->mu, &ep->leaving, deadline)) {}
    ep->kill = 1;
    poke(ep);
    while (!ep->dead) (void)wait_on(&ep->mu, &ep->leaving, FOREVER);
    pthread_mutex_unlock(&ep->mu);
}

/* ── Builtins: connections ────────────────────────────────────────────── */

static quic_conn *conn_of(int64_t raw) { return (quic_conn *)(intptr_t)raw; }

/* Why an operation cannot go on.  Under qc->mu; the caller lets go before it
 * makes a March value. */
static void why_not(quic_conn *qc, int closed_here, qerr *e) {
    if (!qc->ended && qc->c) take_events(qc);    /* it may have ended with the driver yet to look */
    if (closed_here || !qc->ended) *e = (qerr){QE_CLOSED, 0, 0, ""};
    else *e = qc->end;
}

/* [uni]: a stream only we, or only the peer, can write to. */
void *march_quic_open(int64_t raw, int64_t uni, int64_t timeout_ms) {
    quic_conn *qc = conn_of(raw);
    int64_t deadline = deadline_of(timeout_ms), id;
    pthread_mutex_lock(&qc->mu);
    for (;;) {
        mq_rc rc = qc->handle_closed || !qc->c ? MQ_CLOSED : mq_stream_open(qc->c, uni != 0, &id);
        if (rc == MQ_OK) {
            quic_stream *s = stream_new(qc, id, uni ? 1 : 2);
            if (uni) s->at_end = 1;
            qc->users += uni ? 1 : 2;
            atomic_fetch_add(&qc->refs, uni ? 1 : 2);
            pthread_mutex_unlock(&qc->mu);
            return ok_int((int64_t)(intptr_t)s);
        }
        int late = rc == MQ_AGAIN && !wait_on(&qc->mu, &qc->openers[uni != 0], deadline);
        if (rc == MQ_AGAIN && !late) continue;
        qerr e = {QE_TIMEOUT, 0, 0, ""};
        if (!late) why_not(qc, qc->handle_closed, &e);
        pthread_mutex_unlock(&qc->mu);
        return err_of(&e);
    }
}

void *march_quic_accept_stream(int64_t raw, int64_t uni, int64_t timeout_ms) {
    quic_conn *qc = conn_of(raw);
    int64_t deadline = deadline_of(timeout_ms);
    arrivals *a = &qc->arrived[uni != 0];
    pthread_mutex_lock(&qc->mu);
    for (;;) {
        quic_stream *s = qc->handle_closed ? NULL : a->head;
        if (s) {
            if (!(a->head = s->arrived_next)) a->tail = &a->head;
            int n = uni ? 1 : 2;
            atomic_store(&s->refs, n);
            if (uni) s->finished = 1;
            qc->users += n;
            atomic_fetch_add(&qc->refs, n);
            pthread_mutex_unlock(&qc->mu);
            return ok_int((int64_t)(intptr_t)s);
        }
        int over = qc->handle_closed || qc->ended;
        if (!over && wait_on(&qc->mu, &qc->takers[uni != 0], deadline)) continue;
        qerr e = {QE_TIMEOUT, 0, 0, ""};
        if (over) why_not(qc, qc->handle_closed, &e);
        pthread_mutex_unlock(&qc->mu);
        return err_of(&e);
    }
}

/* ("ip:port", protocol) */
void *march_quic_conn_info(int64_t raw) {
    quic_conn *qc = conn_of(raw);
    pthread_mutex_lock(&qc->mu);
    struct sockaddr_storage a = qc->remote;
    char alpn[256];
    memcpy(alpn, qc->alpn, sizeof alpn);
    pthread_mutex_unlock(&qc->mu);
    char ip[INET6_ADDRSTRLEN] = "", out[INET6_ADDRSTRLEN + 16];
    if (a.ss_family == AF_INET) inet_ntop(AF_INET, &((struct sockaddr_in *)&a)->sin_addr, ip, sizeof ip);
    else if (is_v4(&a)) inet_ntop(AF_INET, (char *)&((struct sockaddr_in6 *)&a)->sin6_addr + 12, ip, sizeof ip);
    else inet_ntop(AF_INET6, &((struct sockaddr_in6 *)&a)->sin6_addr, ip, sizeof ip);
    snprintf(out, sizeof out, is_v4(&a) ? "%s:%d" : "[%s]:%d", ip, port_of(&a));
    void *addr = march_string_lit(out, (int64_t)strlen(out));
    return pair(addr, march_string_lit(alpn, (int64_t)strlen(alpn)));
}

/* [round trip in us, window, bytes sent, received, packets sent, received, lost] */
void *march_quic_stats(int64_t raw) {
    quic_conn *qc = conn_of(raw);
    pthread_mutex_lock(&qc->mu);
    mq_conn_stats_t s = qc->stats;
    if (qc->c) mq_conn_stats(qc->c, &s);
    pthread_mutex_unlock(&qc->mu);
    uint64_t v[] = {s.rtt / 1000, s.cwnd, s.bytes_sent, s.bytes_recv, s.pkts_sent, s.pkts_recv, s.pkts_lost};
    void *l = march_alloc(16);
    for (int i = (int)(sizeof v / sizeof *v) - 1; i >= 0; i--) {
        void *k = march_alloc(16 + 16);
        ((march_hdr *)k)->tag = 1;
        *(void **)((char *)k + 16) = tagged((int64_t)v[i]);
        *(void **)((char *)k + 24) = l;
        l = k;
    }
    return l;
}

static uint64_t code_of(int64_t code) { return code < 0 ? 0 : code > MAX_CODE ? (uint64_t)MAX_CODE : (uint64_t)code; }

void march_quic_close(int64_t raw, int64_t code, void *reason) {
    quic_conn *qc = conn_of(raw);
    march_string *r = reason;
    pthread_mutex_lock(&qc->mu);
    if (qc->c && !qc->ended) {
        mq_conn_close(qc->c, code_of(code), r->data, (size_t)r->len, march_mono_ns());
        take_events(qc);
        flush_conn(qc, 0);
    }
    pthread_mutex_unlock(&qc->mu);
}

/* ── Builtins: streams ────────────────────────────────────────────────── */

static quic_stream *stream_of(int64_t raw) { return (quic_stream *)(intptr_t)raw; }

/* Returns when the engine has all of it. */
void *march_quic_write(int64_t raw, void *data, int64_t timeout_ms) {
    quic_stream *s = stream_of(raw);
    quic_conn *qc = s->qc;
    march_string *d = data;
    size_t off = 0, n = (size_t)d->len;
    int64_t deadline = deadline_of(timeout_ms);
    qerr e = {0, 0, 0, ""};
    pthread_mutex_lock(&qc->mu);
    while (e.kind == 0) {
        size_t took = 0;
        uint64_t code = 0;
        if (s->wr_closed || s->finished) { e.kind = QE_CLOSED; break; }
        if (s->stopped) { e.kind = QE_STOPPED; e.code = s->wr_code; break; }
        mq_rc rc = qc->c ? mq_stream_write(qc->c, s->id, (const uint8_t *)d->data + off, n - off, &took, &code) : MQ_CLOSED;
        if (rc == MQ_STOPPED) { s->stopped = 1; s->wr_code = code; continue; }
        if (rc == MQ_CLOSED) { why_not(qc, 0, &e); break; }
        off += took;
        if (took > 0) flush_conn(qc, 0);     /* lets go of the lock */
        if (off == n) break;
        /* The endpoint as a whole is full: only its driver looks for room, so it
         * must not sleep for long. */
        if (took == 0 && mq_endpoint_blocked(qc->ep->mq)
            && atomic_load(&qc->ep->asleep_until) > march_mono_ns() + 20 * MQ_MS) {
            pthread_mutex_lock(&qc->ep->mu);
            poke(qc->ep);
            pthread_mutex_unlock(&qc->ep->mu);
        }
        /* It may have become writable while we sent; the event is then past. */
        if (took == 0 && !wait_on(&qc->mu, &s->wr, deadline)) e.kind = QE_TIMEOUT;
    }
    pthread_mutex_unlock(&qc->mu);
    return e.kind ? err_of(&e) : result(0, NULL);
}

void *march_quic_finish(int64_t raw) {
    quic_stream *s = stream_of(raw);
    quic_conn *qc = s->qc;
    qerr e = {0, 0, 0, ""};
    pthread_mutex_lock(&qc->mu);
    if (s->finished || s->wr_closed) e.kind = QE_CLOSED;
    else if (s->stopped) { e.kind = QE_STOPPED; e.code = s->wr_code; }
    else if (!qc->c || mq_stream_finish(qc->c, s->id) != MQ_OK) why_not(qc, 0, &e);
    else {
        s->finished = 1;
        flush_conn(qc, 0);
    }
    pthread_mutex_unlock(&qc->mu);
    return e.kind ? err_of(&e) : result(0, NULL);
}

void march_quic_reset(int64_t raw, int64_t code) {
    quic_stream *s = stream_of(raw);
    quic_conn *qc = s->qc;
    pthread_mutex_lock(&qc->mu);
    if (qc->c && mq_stream_reset(qc->c, s->id, code_of(code)) == MQ_OK) {
        s->finished = 1;
        flush_conn(qc, 0);
    }
    pthread_mutex_unlock(&qc->mu);
}

#define READ_MAX 65536
/* Ok(""): the peer has finished, and all of it has been read. */
void *march_quic_read(int64_t raw, int64_t max, int64_t timeout_ms) {
    quic_stream *s = stream_of(raw);
    quic_conn *qc = s->qc;
    size_t cap = max < 1 ? 1 : max > READ_MAX ? READ_MAX : (size_t)max, got = 0;
    int64_t deadline = deadline_of(timeout_ms);
    qerr e = {0, 0, 0, ""};
    uint8_t *b = malloc(cap);
    if (!b) return err_text(QE_OPEN, "out of memory");
    pthread_mutex_lock(&qc->mu);
    for (;;) {
        if (s->rd_closed) { e.kind = QE_CLOSED; break; }
        if (s->at_end) break;
        if (s->reset) { e.kind = QE_RESET; e.code = s->rd_code; break; }
        mq_rc rc = qc->c ? mq_stream_read(qc->c, s->id, b, cap, &got, &s->rd_code) : MQ_CLOSED;
        if (rc == MQ_OK) { if (!qc->ended) flush_conn(qc, 0); break; }
        if (rc == MQ_FIN) { s->at_end = 1; if (qc->ended) ask_driver(qc); break; }
        if (rc == MQ_RESET) { s->reset = 1; continue; }
        if (rc != MQ_AGAIN) { why_not(qc, 0, &e); break; }
        if (!wait_on(&qc->mu, &s->rd, deadline)) { e.kind = QE_TIMEOUT; break; }
    }
    pthread_mutex_unlock(&qc->mu);
    void *r = e.kind ? err_of(&e) : result(0, march_string_lit((const char *)b, (int64_t)got));
    free(b);
    return r;
}

void march_quic_stop(int64_t raw, int64_t code) {
    quic_stream *s = stream_of(raw);
    quic_conn *qc = s->qc;
    pthread_mutex_lock(&qc->mu);
    if (qc->c && mq_stream_stop(qc->c, s->id, code_of(code)) == MQ_OK && !qc->ended) flush_conn(qc, 0);
    pthread_mutex_unlock(&qc->mu);
}

/* ── Handles ──────────────────────────────────────────────────────────── */

/* march_handle_close, with uses in flight: wake them. */
static void cancel_ep(int64_t raw, int64_t aux) {
    (void)aux;
    quic_ep *ep = (quic_ep *)(intptr_t)raw;
    pthread_mutex_lock(&ep->mu);
    ep_refuse(ep);
    pthread_mutex_unlock(&ep->mu);
}
static void cancel_conn(int64_t raw, int64_t aux) {
    (void)aux;
    quic_conn *qc = conn_of(raw);
    pthread_mutex_lock(&qc->mu);
    qc->handle_closed = 1;
    for (int i = 0; i < 2; i++) { wake_all(&qc->openers[i]); wake_all(&qc->takers[i]); }
    pthread_mutex_unlock(&qc->mu);
}
static void cancel_send(int64_t raw, int64_t aux) {
    (void)aux;
    quic_stream *s = stream_of(raw);
    pthread_mutex_lock(&s->qc->mu);
    s->wr_closed = 1;
    wake_all(&s->wr);
    pthread_mutex_unlock(&s->qc->mu);
}
static void cancel_recv(int64_t raw, int64_t aux) {
    (void)aux;
    quic_stream *s = stream_of(raw);
    pthread_mutex_lock(&s->qc->mu);
    s->rd_closed = 1;
    wake_all(&s->rd);
    pthread_mutex_unlock(&s->qc->mu);
}

/* The last use has left, or the last reference is gone: on any thread. */
static void release_ep(int64_t raw, int64_t aux) {
    cancel_ep(raw, aux);
    ep_unref((quic_ep *)(intptr_t)raw);
}
static void release_conn(int64_t raw, int64_t aux) {
    (void)aux;
    quic_conn *qc = conn_of(raw);
    pthread_mutex_lock(&qc->mu);
    qc->handle_closed = 1;
    conn_unuse(qc, 1);
}
static void release_stream(quic_stream *s) {
    quic_conn *qc = s->qc;
    if (atomic_fetch_sub(&s->refs, 1) == 1) stream_free(s);
    conn_unuse(qc, 1);
}
static void release_send(int64_t raw, int64_t aux) {
    (void)aux;
    quic_stream *s = stream_of(raw);
    pthread_mutex_lock(&s->qc->mu);
    if (s->qc->c && !s->finished) (void)mq_stream_reset(s->qc->c, s->id, 0);
    release_stream(s);
}
static void release_recv(int64_t raw, int64_t aux) {
    (void)aux;
    quic_stream *s = stream_of(raw);
    pthread_mutex_lock(&s->qc->mu);
    if (s->qc->c) (void)mq_stream_stop(s->qc->c, s->id, 0);
    release_stream(s);
}

__attribute__((constructor))
static void register_handles(void) {
    march_handle_set_releaser(MARCH_HANDLE_QUIC_ENDPOINT, release_ep);
    march_handle_set_releaser(MARCH_HANDLE_QUIC_CONN, release_conn);
    march_handle_set_releaser(MARCH_HANDLE_QUIC_SEND, release_send);
    march_handle_set_releaser(MARCH_HANDLE_QUIC_RECV, release_recv);
    march_handle_set_canceller(MARCH_HANDLE_QUIC_ENDPOINT, cancel_ep);
    march_handle_set_canceller(MARCH_HANDLE_QUIC_CONN, cancel_conn);
    march_handle_set_canceller(MARCH_HANDLE_QUIC_SEND, cancel_send);
    march_handle_set_canceller(MARCH_HANDLE_QUIC_RECV, cancel_recv);
}

#endif /* MARCH_QUIC */
