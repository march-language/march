/* runtime/march_http_io.c — Non-blocking I/O state machines for the event loop.
 *
 * Implements:
 *   - march_set_nonblocking()     — set O_NONBLOCK on an fd
 *   - march_recv_nonblocking()    — accumulate data, detect complete requests
 *   - march_send_nonblocking()    — drain iovec with partial-write tracking
 *   - conn_state_alloc/free()     — per-thread free-list pool
 */

#include "march_http_io.h"
#include "march_http_parse_simd.h"
#define MARCH_TLS_VIA_OPS     /* TLS through g_march_tls_ops: see march_tls_ops.h */
#include "march_tls_ops.h"
#include "march_https.h"    /* march_http_max_request */

#include <sys/socket.h>
#include <sys/uio.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <time.h>
#if defined(__APPLE__)
#  include <malloc/malloc.h>          /* malloc_zone_pressure_relief */
#elif defined(__GLIBC__)
#  include <malloc.h>                 /* malloc_trim */
#endif
#ifdef MARCH_USE_MIMALLOC
#  include "third_party/mimalloc/include/mimalloc.h"   /* mi_collect */
#endif

/* ── O_NONBLOCK helper ────────────────────────────────────────────────── */

int march_set_nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return -1;
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

/* ── Header-end scan (both servers' header/body deadlines) ─────────────── */

int march_http_has_header_end(const char *buf, size_t len) {
    const char *p = buf, *end = buf + len;
    while (end - p >= 4) {
        const char *r = memchr(p, '\r', (size_t)(end - p - 3));
        if (!r) return 0;
        if (r[1] == '\n' && r[2] == '\r' && r[3] == '\n') return 1;
        p = r + 1;
    }
    return 0;
}

/* ── Request size cap (both servers) ──────────────────────────────────── */

const char march_http_413_response[] =
    "HTTP/1.1 413 Payload Too Large\r\n"
    "Content-Type: text/plain\r\n"
    "Content-Length: 17\r\n"
    "Connection: close\r\n"
    "\r\n"
    "Request Too Large";
const size_t march_http_413_response_len = sizeof march_http_413_response - 1;

static const char http_400_response[] =
    "HTTP/1.1 400 Bad Request\r\n"
    "Content-Length: 11\r\n"
    "Connection: close\r\n"
    "\r\n"
    "Bad Request";
static const char http_501_response[] =
    "HTTP/1.1 501 Not Implemented\r\n"
    "Content-Length: 15\r\n"
    "Connection: close\r\n"
    "\r\n"
    "Not Implemented";

const char *march_http_reject_response(int parse_result, size_t *len) {
    if (parse_result == MARCH_HTTP_PARSE_UNSUPPORTED) {
        *len = sizeof http_501_response - 1;
        return http_501_response;
    }
    *len = sizeof http_400_response - 1;
    return http_400_response;
}

/* Content-Length of a parsed request, saturating instead of wrapping (the
 * parser's own reader wraps on a 20-digit value, which must not slip under
 * the cap); 0 when absent. */
static size_t content_length_sat(const march_http_request_t *req) {
    for (size_t i = 0; i < req->num_headers; i++) {
        const march_http_header_t *h = &req->headers[i];
        if (h->name_len != 14) continue;
        int match = 1;
        for (size_t j = 0; j < 14; j++) {
            char ch = h->name[j];
            if (ch >= 'A' && ch <= 'Z') ch = (char)(ch - 'A' + 'a');
            if (ch != "content-length"[j]) { match = 0; break; }
        }
        if (!match) continue;
        size_t j = 0, v = 0;
        while (j < h->value_len && (h->value[j] == ' ' || h->value[j] == '\t')) j++;
        for (; j < h->value_len; j++) {
            char ch = h->value[j];
            if (ch < '0' || ch > '9') break;
            size_t d = (size_t)(ch - '0');
            if (v > (SIZE_MAX - d) / 10) return SIZE_MAX;
            v = v * 10 + d;
        }
        return v;
    }
    return 0;
}

int march_http_request_over_cap(const char *buf, size_t len, size_t max) {
    if (len == 0) return 0;
    /* Incomplete at max bytes: it needs at least one more, so it is over.
     * (A request of exactly max bytes would have parsed complete.) */
    if (len >= max) return 1;
    march_http_request_t req;
    int hdr = march_http_parse_request_simd(buf, len, &req);
    if (hdr <= 0) return 0;                 /* headers incomplete (or malformed) */
    size_t cl = content_length_sat(&req);
    return cl > max || (size_t)hdr > max - cl;
}

/* ── Non-blocking recv ────────────────────────────────────────────────── */

/* Make room for at least one more byte in c->rbuf, never past max; 0 ok,
 * -1 at the cap or out of memory. */
static int rbuf_reserve(conn_state_t *c, size_t max) {
    if (c->rbuf_len < c->rbuf_cap) return 0;
    if (c->rbuf_cap >= max && c->rbuf_cap > 0) return -1;
    size_t ncap = c->rbuf_cap ? c->rbuf_cap * 2 : CONN_READ_BUF_SIZE;
    if (c->rbuf_cap > 0 && ncap > max) ncap = max;
    char *nbuf = (char *)realloc(c->rbuf, ncap);
    if (!nbuf) return -1;
    c->rbuf     = nbuf;
    c->rbuf_cap = ncap;
    return 0;
}

static int rbuf_has_request(conn_state_t *c) {
    if (c->rbuf_len == 0) return 0;
    march_http_request_t probe;
    size_t consumed = 0;
    /* A request that will be refused counts: it is answered right away. */
    return march_http_parse_pipelined(c->rbuf, c->rbuf_len, &probe, 1, &consumed) != 0;
}

/* The TLS read edge: drain the socket into the session (edge-triggered:
 * read until EAGAIN), advance the handshake, then decrypt everything
 * available into rbuf. The caller flushes the session's output afterwards
 * (handshake messages, session tickets). */
static io_result_t recv_tls(conn_state_t *c) {
    int peer_closed = 0;
    for (;;) {
        char tmp[16384];
        ssize_t n = recv(c->fd, tmp, sizeof tmp, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            return IO_ERROR;
        }
        if (n == 0) { peer_closed = 1; break; }
        if (mts_feed(c->tls, tmp, (size_t)n) != 0) return IO_ERROR;
    }
    if (!mts_is_established(c->tls)) {
        mts_rc h = mts_handshake(c->tls);
        if (h == MTS_FAIL) return IO_ERROR;
        if (h != MTS_DONE) return peer_closed ? IO_ERROR : IO_PARTIAL;
    }
    size_t max = march_http_max_request();
    for (;;) {
        if (rbuf_reserve(c, max) != 0) {
            if (rbuf_has_request(c)) return IO_COMPLETE;
            return march_http_request_over_cap(c->rbuf, c->rbuf_len, max)
                   ? IO_TOO_LARGE : IO_ERROR;
        }
        size_t k = 0;
        mts_rc r = mts_read(c->tls, c->rbuf + c->rbuf_len, c->rbuf_cap - c->rbuf_len, &k);
        c->rbuf_len += k;
        if (r == MTS_NEED_INPUT) break;
        if (r == MTS_EOF) { peer_closed = 1; break; }
        if (r == MTS_FAIL) return IO_ERROR;
    }
    if (rbuf_has_request(c)) return IO_COMPLETE;
    if (c->rbuf_len > 0 && march_http_request_over_cap(c->rbuf, c->rbuf_len, max))
        return IO_TOO_LARGE;
    conn_state_read_drained(c);
    return peer_closed ? IO_ERROR : IO_PARTIAL;
}

io_result_t march_recv_raw(conn_state_t *c) {
    /* The HTTP/2 path hands rbuf to its engine after every read, so the
     * buffer stays one read's worth; a full one stops the read (read_more)
     * rather than growing without bound. */
    const size_t cap = 1u << 20;
    int peer_closed = 0, got = 0;
    c->read_more = 0;
    if (c->tls) {
        for (;;) {
            char tmp[16384];
            ssize_t n = recv(c->fd, tmp, sizeof tmp, 0);
            if (n < 0) {
                if (errno == EINTR) continue;
                if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                return IO_ERROR;
            }
            if (n == 0) { peer_closed = 1; break; }
            if (mts_feed(c->tls, tmp, (size_t)n) != 0) return IO_ERROR;
        }
        if (!mts_is_established(c->tls)) {
            mts_rc h = mts_handshake(c->tls);
            if (h == MTS_FAIL) return IO_ERROR;
            if (h != MTS_DONE) return peer_closed ? IO_ERROR : IO_PARTIAL;
        }
        for (;;) {
            if (rbuf_reserve(c, cap) != 0) { c->read_more = 1; return IO_COMPLETE; }
            size_t k = 0;
            mts_rc r = mts_read(c->tls, c->rbuf + c->rbuf_len, c->rbuf_cap - c->rbuf_len, &k);
            c->rbuf_len += k;
            if (k) got = 1;
            if (r == MTS_NEED_INPUT) break;
            if (r == MTS_EOF) { peer_closed = 1; break; }
            if (r == MTS_FAIL) return IO_ERROR;
        }
        if (peer_closed && !got) return IO_ERROR;
        return IO_COMPLETE;          /* established: the caller checks ALPN */
    }
    for (;;) {
        if (rbuf_reserve(c, cap) != 0) { c->read_more = 1; return IO_COMPLETE; }
        ssize_t n = recv(c->fd, c->rbuf + c->rbuf_len, c->rbuf_cap - c->rbuf_len, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            return IO_ERROR;
        }
        if (n == 0) { peer_closed = 1; break; }
        c->rbuf_len += (size_t)n;
        got = 1;
    }
    if (peer_closed && !got) return IO_ERROR;
    return got ? IO_COMPLETE : IO_PARTIAL;
}

int march_tls_write_iov(conn_state_t *c, const struct iovec *iov, int n) {
    for (int i = 0; i < n; i++)
        if (iov[i].iov_len && mts_write(c->tls, iov[i].iov_base, iov[i].iov_len) != 0)
            return -1;
    return 0;
}

io_result_t march_tls_flush(conn_state_t *c, size_t *sent) {
    if (sent) *sent = 0;
    /* Collect: compact first so the buffer does not creep. */
    size_t pending = mts_out_len(c->tls);
    if (pending > 0) {
        if (c->cout_pos > 0 && c->cout_pos == c->cout_len) c->cout_pos = c->cout_len = 0;
        if (c->cout_len + pending > c->cout_cap) {
            size_t ncap = c->cout_cap ? c->cout_cap : 16384;
            while (ncap < c->cout_len + pending) ncap *= 2;
            char *nb = (char *)realloc(c->cout, ncap);
            if (!nb) return IO_ERROR;
            c->cout = nb;
            c->cout_cap = ncap;
        }
        c->cout_len += mts_take_out(c->tls, c->cout + c->cout_len, c->cout_cap - c->cout_len);
    }
    while (c->cout_pos < c->cout_len) {
        ssize_t n = send(c->fd, c->cout + c->cout_pos, c->cout_len - c->cout_pos, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) return IO_PARTIAL;
            return IO_ERROR;
        }
        c->cout_pos += (size_t)n;
        if (sent) *sent += (size_t)n;
    }
    c->cout_pos = c->cout_len = 0;
    /* A connection that once sent a large response should not keep the
     * buffer while it idles. */
    if (c->cout_cap > 256 * 1024) {
        march_http_note_freed(c->cout_cap);
        free(c->cout); c->cout = NULL; c->cout_cap = 0;
    }
    return IO_COMPLETE;
}

void march_tls_conn_free_out(conn_state_t *c) {
    free(c->cout);
    c->cout = NULL;
    c->cout_len = c->cout_pos = c->cout_cap = 0;
}

io_result_t march_recv_nonblocking(conn_state_t *c) {
    if (c->tls) return recv_tls(c);
    /* Drain until EAGAIN, growing the buffer as needed.
     *
     * Both halves matter, and the event loop is edge-triggered (EPOLLET /
     * EV_CLEAR):
     *
     *   - Draining: with edge triggering the kernel reports readability only
     *     on a transition. Stopping while data remains means no further event
     *     is delivered for it.
     *   - Growing: the buffer used to be a fixed 64 KB inline array. A request
     *     whose body exceeded that filled it, failed to parse, and returned
     *     IO_PARTIAL — after which handle_read waited for an event that could
     *     never arrive. The connection hung until the client or proxy gave up,
     *     with nothing logged, because the request was never dispatched. Any
     *     upload over 64 KB was affected.
     *
     * A request that cannot fit march_http_max_request() is refused
     * (IO_TOO_LARGE), which is where the thread-pool server draws the line
     * too. It is refused as soon as its headers are in when their
     * Content-Length already passes the cap, so an oversized upload costs
     * at most one read's worth of buffer, not the cap. */
    size_t max = march_http_max_request();
    c->read_more = 0;
    for (;;) {
        if (c->rbuf_len == c->rbuf_cap) {
            if (rbuf_reserve(c, max) != 0) {
                /* Full: requests left behind a deferred write may be
                 * complete; only an incomplete front request is too large. */
                if (rbuf_has_request(c)) { c->read_more = 1; return IO_COMPLETE; }
                return (c->rbuf_cap >= max) ? IO_TOO_LARGE : IO_ERROR;
            }
        }

        size_t  room = c->rbuf_cap - c->rbuf_len;
        ssize_t n = recv(c->fd, c->rbuf + c->rbuf_len, room, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;  /* drained */
            return IO_ERROR;
        }
        if (n == 0)
            return IO_ERROR;   /* peer closed */

        c->rbuf_len += (size_t)n;

        /* A complete request may be available already; dispatch it without
         * waiting for the socket to run dry. A request whose body is still
         * arriving does not parse, so this keeps draining for those. */
        march_http_request_t probe;
        size_t consumed = 0;
        if (march_http_parse_pipelined(c->rbuf, c->rbuf_len,
                                       &probe, 1, &consumed) != 0) {
            /* A short read emptied the socket; a full one may not have.
             * (An invalid request counts: it is answered and closed.) */
            c->read_more = ((size_t)n == room);
            return IO_COMPLETE;
        }
        /* Incomplete: refuse it now if it can never fit. */
        if (march_http_request_over_cap(c->rbuf, c->rbuf_len, max))
            return IO_TOO_LARGE;
    }

    /* Socket drained. One last parse: the final recv may have completed a
     * request exactly as the buffer ran dry. */
    if (c->rbuf_len > 0) {
        march_http_request_t probe;
        size_t consumed = 0;
        if (march_http_parse_pipelined(c->rbuf, c->rbuf_len,
                                       &probe, 1, &consumed) != 0)
            return IO_COMPLETE;
    }
    conn_state_read_drained(c);   /* a wakeup that brought nothing holds nothing */
    return IO_PARTIAL;
}

/* ── Non-blocking send ────────────────────────────────────────────────── */

io_result_t march_send_nonblocking(conn_state_t *c) {
    while (c->wbuf_pos < c->wbuf_count) {
        int remaining = c->wbuf_count - c->wbuf_pos;
        ssize_t n = writev(c->fd,
                           &c->wbuf[c->wbuf_pos],
                           remaining);
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK)
                return IO_PARTIAL;
            if (errno == EINTR)
                continue;
            return IO_ERROR;
        }

        /* Advance past fully-sent iovec entries. */
        size_t sent = (size_t)n;
        while (sent > 0 && c->wbuf_pos < c->wbuf_count) {
            struct iovec *v = &c->wbuf[c->wbuf_pos];
            if (sent >= v->iov_len) {
                sent -= v->iov_len;
                c->wbuf_pos++;
            } else {
                v->iov_base = (char *)v->iov_base + sent;
                v->iov_len -= sent;
                sent = 0;
            }
        }
    }
    return IO_COMPLETE;
}

/* ── Per-thread connection state pool ─────────────────────────────────── */

/* A connection's resident cost is what it touches: the small conn_state_t,
 * the pages of rbuf that recv() fills, the write block and the parked
 * results only while a write is deferred.  Nothing here memsets a buffer,
 * and an idle keep-alive connection holds nothing but its conn_state_t.
 *
 * Closed connections go back to the thread's free list, up to
 * CONN_FREE_LIST_MAX; past that their memory goes back to malloc.  Before the
 * cap, a burst of c connections left c pooled objects (each with a 64 KB
 * read buffer and 24 KB of inline write state, all of it written by the
 * allocation memset) resident for the life of the thread. */

static _Thread_local conn_state_t *tl_free_list = NULL;
static _Thread_local int           tl_free_n    = 0;

#define CONN_WBUF_BYTES    ((size_t)CONN_BATCH_IOV_MAX * sizeof(struct iovec))
#define CONN_PENDING_BYTES ((size_t)EVLOOP_PIPELINE_BATCH * sizeof(void *))
#define CONN_WRITE_BLOCK_BYTES \
    (CONN_WBUF_BYTES + CONN_PENDING_BYTES + MARCH_RESPONSE_SCRATCH_SIZE)

int conn_state_reserve_write(conn_state_t *c) {
    if (c->wbuf) return 0;
    /* One block: the iovec array, the parked-result slots, then the scratch
     * snapshot.  Not zeroed — evloop_defer_write writes every entry it
     * later reads, and pending_release_n says which slots are live. */
    char *blk = (char *)malloc(CONN_WRITE_BLOCK_BYTES);
    if (!blk) return -1;
    c->wbuf            = (struct iovec *)blk;
    c->pending_release = (void **)(blk + CONN_WBUF_BYTES);
    c->scratch_snap    = blk + CONN_WBUF_BYTES + CONN_PENDING_BYTES;
    return 0;
}

void conn_state_write_drained(conn_state_t *c) {
    c->wbuf_count = 0;
    c->wbuf_pos   = 0;
    c->scratch_snap_len = 0;
    if (!c->wbuf) return;
    /* The caller released the parked results first. */
    c->pending_release_n = 0;
    free(c->wbuf);                       /* the slots and snapshot live in it */
    c->wbuf = NULL;
    c->pending_release = NULL;
    c->scratch_snap = NULL;
    march_http_note_freed(CONN_WRITE_BLOCK_BYTES);
}

int conn_state_park_pending(conn_state_t *c, void *conn) {
    if (!c->pending_release) return -1;  /* reserve_write first */
    if (c->pending_release_n >= EVLOOP_PIPELINE_BATCH) return -1;
    c->pending_release[c->pending_release_n++] = conn;
    return 0;
}

void conn_state_read_drained(conn_state_t *c) {
    if (c->rbuf_len != 0 || !c->rbuf) return;
    if (c->rbuf_cap > CONN_READ_BUF_SIZE) march_http_note_freed(c->rbuf_cap);
    free(c->rbuf);
    c->rbuf = NULL;
    c->rbuf_cap = 0;
}

/* Everything a conn_state_t owns besides itself (parked results are the
 * event loop's to release first). */
static void conn_state_drop_buffers(conn_state_t *c) {
    if (c->rbuf_cap > CONN_READ_BUF_SIZE) march_http_note_freed(c->rbuf_cap);
    free(c->rbuf);
    c->rbuf = NULL;
    c->rbuf_cap = 0;
    c->rbuf_len = 0;
    conn_state_write_drained(c);
}

conn_state_t *conn_state_alloc(void) {
    conn_state_t *c = tl_free_list;
    if (!c) return (conn_state_t *)calloc(1, sizeof(conn_state_t));
    tl_free_list = c->next_free;
    tl_free_n--;
    memset(c, 0, sizeof(conn_state_t));  /* pooled objects own no buffers */
    return c;
}

void conn_state_free(conn_state_t *c) {
    conn_state_drop_buffers(c);
    if (tl_free_n >= CONN_FREE_LIST_MAX) {
        march_http_note_freed(sizeof(conn_state_t));
        free(c);
        return;
    }
    c->next_free = tl_free_list;
    tl_free_list = c;
    tl_free_n++;
}

void conn_state_thread_done(void) {
    for (conn_state_t *c; (c = tl_free_list);) { tl_free_list = c->next_free; free(c); }
    tl_free_n = 0;
}

/* ── Returning freed memory to the OS ─────────────────────────────────── */

/* Freed connection memory is process-wide (one malloc), so is the count. */
#define MARCH_HTTP_RELIEF_BYTES   (1u << 20)   /* 1 MiB freed */
#define MARCH_HTTP_RELIEF_GAP_MS  1000         /* at most once a second */

static _Atomic size_t  g_http_freed_bytes;
static _Atomic int64_t g_http_last_relief_ms;
/* Bumped by each relief.  March objects (request and response strings)
 * come from mimalloc, whose heaps are per thread: every loop thread
 * collects its own once per relief (tl_relief_seen). */
static _Atomic unsigned g_http_relief_epoch;
static _Thread_local unsigned tl_relief_seen;

void march_http_note_freed(size_t bytes) {
    atomic_fetch_add_explicit(&g_http_freed_bytes, bytes, memory_order_relaxed);
}

static void collect_thread_heap(void) {
    unsigned e = atomic_load_explicit(&g_http_relief_epoch, memory_order_relaxed);
    if (e == tl_relief_seen) return;
    tl_relief_seen = e;
#ifdef MARCH_USE_MIMALLOC
    mi_collect(true);
#endif
}

void march_http_maybe_release_memory(void) {
    collect_thread_heap();
    if (atomic_load_explicit(&g_http_freed_bytes, memory_order_relaxed)
            < MARCH_HTTP_RELIEF_BYTES)
        return;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    int64_t now  = (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
    int64_t last = atomic_load_explicit(&g_http_last_relief_ms, memory_order_relaxed);
    if (now - last < MARCH_HTTP_RELIEF_GAP_MS) return;
    /* One thread wins the second; the others go back to waiting. */
    if (!atomic_compare_exchange_strong(&g_http_last_relief_ms, &last, now)) return;
    atomic_store_explicit(&g_http_freed_bytes, 0, memory_order_relaxed);
#if defined(__APPLE__)
    malloc_zone_pressure_relief(NULL, 0);
#elif defined(__GLIBC__)
    malloc_trim(0);
#endif
    atomic_fetch_add_explicit(&g_http_relief_epoch, 1, memory_order_relaxed);
    collect_thread_heap();
}
