/* runtime/march_http_io.h — Non-blocking I/O infrastructure for the event loop.
 *
 * Defines per-connection state (conn_state_t) and non-blocking recv/send
 * state machines used by the kqueue/epoll event loop (march_http_evloop.c).
 *
 * Each connection progresses through phases:
 *   READING  → accumulate bytes until a complete HTTP request is buffered
 *   WRITING  → drain the response iovec until all bytes are sent
 *
 * The conn_state_t objects are pooled per-thread via a lock-free free-list
 * to avoid malloc/free on the hot path.
 */
#pragma once

#include "march_http_response.h"
#include "march_http_parse_simd.h"
#include <stdint.h>
#include <stddef.h>
#include <sys/uio.h>

/* ── Batch write sizing ───────────────────────────────────────────────── */

/* Maximum iovecs in one pipelined response batch.
 * EVLOOP_PIPELINE_BATCH(32) requests × ~16 iov/request typical = 512.
 * conn_state_t.wbuf is sized to this so it can hold a full deferred batch. */
#define CONN_BATCH_IOV_MAX 512

/* ── Connection phases ────────────────────────────────────────────────── */

typedef enum {
    CONN_PHASE_READING,          /* waiting for complete request(s) */
    CONN_PHASE_WRITING,          /* draining response iovec */
} conn_phase_t;

/* ── Per-connection read buffer ───────────────────────────────────────── */

/* Initial per-connection read buffer.  64 KB is enough for many pipelined GET
 * requests in a single recv() call; it GROWS on demand (doubling) for requests
 * with larger bodies — see march_recv_nonblocking. */
#define CONN_READ_BUF_SIZE (64 * 1024)

/* The ceiling on one buffered request is not a constant: both servers read
 * march_http_max_request() (march_https.h; HttpServer.max_request_bytes,
 * default 32 MiB), so the two refuse the same things. */

/* ── Per-connection state ─────────────────────────────────────────────── */

/* Maximum pipelined requests parsed from a single buffer slice. */
#define EVLOOP_PIPELINE_BATCH 32

typedef struct march_tls_session march_tls_session_t;   /* march_tls_session.h */

typedef struct conn_state conn_state_t;
struct conn_state {
    int           fd;
    conn_phase_t  phase;
    int           keep_alive;

    /* ── Read state ─────────────────────────────────────────────────── */
    /* Heap-allocated and grown on demand, NOT inline: the event loop is
     * edge-triggered, so a full buffer that cannot be grown is a permanent
     * stall — no further readable event is delivered for data already sitting
     * in the socket, and the connection hangs until the peer gives up.
     * Retained across free-list reuse so a busy connection allocates once. */
    char         *rbuf;                  /* NULL until the first read */
    size_t        rbuf_cap;              /* allocated bytes */
    size_t        rbuf_len;              /* valid bytes in rbuf */

    /* ── Write state ────────────────────────────────────────────────── */
    /* Holds remaining iovecs when a batch writev returns EAGAIN.
     * Sized to hold a full CONN_BATCH_IOV_MAX-entry batch (defined above). */
    struct iovec  wbuf[CONN_BATCH_IOV_MAX];
    int           wbuf_count;
    int           wbuf_pos;              /* next iovec entry to send */

    /* Snapshot of TLS scratch bytes used by this batch's responses.
     * Must be exactly MARCH_RESPONSE_SCRATCH_SIZE so the pointer fixup in
     * evloop_defer_write is always safe — any TLS scratch offset is valid. */
    char          scratch_snap[MARCH_RESPONSE_SCRATCH_SIZE];
    size_t        scratch_snap_len;

    /* Handler results whose response bytes are still in flight (a deferred
     * write keeps iovecs pointing into their body/header strings).  Released
     * through the March-side drop (march_http_release_conn) when the write
     * completes or the connection closes — never before. */
    void         *pending_release[EVLOOP_PIPELINE_BATCH];
    int           pending_release_n;

    /* ── Deadline (march_http_evloop.c) ──────────────────────────────── */
    /* Each connection is in exactly one timed phase (TLS handshake, idle,
     * headers, body, write) or none (an upgraded WebSocket). deadline_ms is
     * when that phase gives up; heap_pos is the connection's 1-based slot
     * in its thread's deadline heap, 0 when it is not in it (so a zeroed
     * conn_state_t is correctly "not timed"). */
    int64_t       deadline_ms;
    int           timed_phase;
    int           heap_pos;

    /* ── TLS and listener (march_http_evloop.c) ─────────────────────── */
    /* tls is NULL for a plain connection, which then never touches the
     * fields below it. For a TLS connection, rbuf holds DECRYPTED bytes;
     * response plaintext is encrypted into the session and its ciphertext
     * collected in cout, which this connection owns until it is sent. */
    march_tls_session_t *tls;
    char         *cout;
    size_t        cout_len, cout_pos, cout_cap;
    void         *pipeline;              /* the accepting listener's pipeline */
    /* The Socket in this connection's Conns (march_http_conn_sock), made at
     * its first request; closed and released when the loop lets go of the
     * fd (march_http_conn_sock_done). NULL until then. */
    void         *sock;

    /* A WebSocket upgrade waiting for this connection's earlier responses
     * to drain before the fd goes to its handler thread (TLS only). */
    int           ws_pending;
    void         *ws_closure;            /* one reference, for the handler call */
    char         *ws_key;                /* Sec-WebSocket-Key, malloc'd copy */
    size_t        ws_key_len;

    /* ── Free-list link ─────────────────────────────────────────────── */
    conn_state_t *next_free;
};

/* ── Non-blocking I/O return codes ───────────────────────────────────── */

typedef enum {
    IO_COMPLETE,   /* operation finished (full request read / response sent) */
    IO_PARTIAL,    /* need more events (EAGAIN) */
    IO_ERROR,      /* unrecoverable error — close connection */
    IO_TOO_LARGE,  /* the request at the front is over the size cap: answer
                      413 and close (recv only) */
} io_result_t;

/* ── Non-blocking recv ────────────────────────────────────────────────── */

/* Read available data from c->fd into c->rbuf.  Returns:
 *   IO_COMPLETE  — at least one complete HTTP request is in the buffer
 *   IO_PARTIAL   — got EAGAIN, need to wait for more readability
 *   IO_ERROR     — connection closed or fatal error
 *   IO_TOO_LARGE — the request at the front cannot fit march_http_max_request()
 *                  (its Content-Length says so, or its bytes already passed it) */
io_result_t march_recv_nonblocking(conn_state_t *c);

/* ── Non-blocking send ────────────────────────────────────────────────── */

/* Drain c->wbuf[wbuf_pos..wbuf_count] to c->fd.  Returns:
 *   IO_COMPLETE — entire response sent
 *   IO_PARTIAL  — got EAGAIN, need to wait for writability
 *   IO_ERROR    — fatal write error */
io_result_t march_send_nonblocking(conn_state_t *c);

/* ── TLS edges ────────────────────────────────────────────────────────── */

/* Encrypt the plaintext in iov[0..n) into c->tls; 0 ok, -1 on a TLS error.
 * The bytes are copied: the caller may release them immediately. */
int march_tls_write_iov(conn_state_t *c, const struct iovec *iov, int n);

/* Collect the session's pending ciphertext into c->cout and send what the
 * socket takes. IO_COMPLETE when nothing is left, IO_PARTIAL on EAGAIN,
 * IO_ERROR on a send error. *sent (may be NULL) gets the bytes sent. */
io_result_t march_tls_flush(conn_state_t *c, size_t *sent);

/* Release c->cout (on close or detach). */
void march_tls_conn_free_out(conn_state_t *c);

/* ── Connection state pool (per-thread) ──────────────────────────────── */

/* Allocate a conn_state_t from the calling thread's free-list, or malloc
 * a fresh one if the list is empty.  The returned object is zeroed except
 * for the free-list pointer. */
conn_state_t *conn_state_alloc(void);

/* Return a conn_state_t to the calling thread's free-list for reuse. */
void conn_state_free(conn_state_t *c);

/* ── Helpers ──────────────────────────────────────────────────────────── */

/* 1 if buf[0..len) contains CRLFCRLF, the end of a request's headers. */
int march_http_has_header_end(const char *buf, size_t len);

/* 1 when the request at the front of buf[0..len), which is NOT yet complete,
 * can never fit in max bytes (headers + body): either len already reached
 * max (it still needs more), or its headers are in and header bytes +
 * Content-Length pass it.
 * Lets a server refuse an oversized upload as soon as its headers arrive,
 * without buffering the body. */
int march_http_request_over_cap(const char *buf, size_t len, size_t max);

/* The response both servers send for an oversized request. */
extern const char   march_http_413_response[];
extern const size_t march_http_413_response_len;

/* Set fd to O_NONBLOCK.  Returns 0 on success, -1 on error. */
int march_set_nonblocking(int fd);
