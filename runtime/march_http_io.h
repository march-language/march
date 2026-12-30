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
#include "march_http_mux.h"
#include <stdint.h>
#include <stddef.h>
#include <sys/uio.h>
#include <netinet/in.h>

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

/* Initial per-connection read buffer.  16 KB holds hundreds of pipelined GET
 * requests in a single recv() call; it GROWS on demand (doubling) for requests
 * with larger bodies — see march_recv_nonblocking.  It exists only while the
 * connection has unconsumed bytes: once a read's requests are all served the
 * buffer is freed (conn_state_read_drained), so an idle keep-alive connection
 * holds none, and malloc hands the same few hot buffers from one connection
 * to the next. */
#define CONN_READ_BUF_SIZE (16 * 1024)

/* Most conn_state_t objects a loop thread keeps on its free list for reuse.
 * Past this, a closed connection's state and buffers go back to malloc, so a
 * burst of connections does not stay resident after it ends.  Reuse within a
 * thread is LIFO, so a steady load reuses the same few hot objects. */
#define CONN_FREE_LIST_MAX 16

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
     * Freed whenever it is drained (conn_state_read_drained). */
    char         *rbuf;                  /* NULL until the first read */
    size_t        rbuf_cap;              /* allocated bytes */
    size_t        rbuf_len;              /* valid bytes in rbuf */
    /* Set when march_recv_nonblocking returned IO_COMPLETE straight after
     * a recv that filled all the room it had: the socket may hold more,
     * and (edge-triggered) no new event will say so.  The loop re-arms the
     * read once it has served what is buffered. */
    int           read_more;

    /* ── Write state ────────────────────────────────────────────────── */
    /* Holds remaining iovecs when a batch writev returns EAGAIN.
     * CONN_BATCH_IOV_MAX entries (defined above) once allocated.
     *
     * wbuf and scratch_snap are NOT inline: together they are 24 KB, and
     * most connections never defer a write.  Inline, every connection paid
     * for them (and the allocation memset touched every page), which is
     * where most of a connection's resident memory went.  Both live in one
     * block allocated when a write is deferred (conn_state_reserve_write)
     * and freed as soon as that write drains (conn_state_write_drained), so
     * a connection that was once slow to read does not keep 24 KB for the
     * rest of its keep-alive life. */
    struct iovec *wbuf;                  /* NULL until the first deferred write */
    int           wbuf_count;
    int           wbuf_pos;              /* next iovec entry to send */

    /* Snapshot of TLS scratch bytes used by this batch's responses.
     * Exactly MARCH_RESPONSE_SCRATCH_SIZE bytes once allocated, so the
     * pointer fixup in evloop_defer_write is always safe — any TLS scratch
     * offset is valid.  Points into wbuf's block. */
    char         *scratch_snap;
    size_t        scratch_snap_len;

    /* Handler results whose response bytes are still in flight (a deferred
     * write keeps iovecs pointing into their body/header strings).  Released
     * through the March-side drop (march_http_release_conn) when the write
     * completes or the connection closes — never before. */
    /* EVLOOP_PIPELINE_BATCH slots in the write block (so they exist
     * whenever a write is deferred, and an idle connection does not carry
     * 256 bytes of empty slots). */
    void        **pending_release;       /* NULL without a write block */
    int           pending_release_n;

    /* ── Deadline (march_http_evloop.c) ──────────────────────────────── */
    /* Each connection is in exactly one timed phase (TLS handshake, idle,
     * headers, body, write) or none (an upgraded WebSocket). deadline_ms is
     * when that phase gives up.  The connection sits in its thread's
     * timing wheel (march_http_evloop.c) on an intrusive list: tw_slot is
     * its wheel slot + 1, 0 when it is not timed (so a zeroed conn_state_t
     * is correctly "not timed"). */
    int64_t       deadline_ms;
    int           timed_phase;
    int           tw_slot;
    conn_state_t *tw_next;
    conn_state_t *tw_prev;

    /* ── TLS and listener (march_http_evloop.c) ─────────────────────── */
    /* tls is NULL for a plain connection, which then never touches the
     * fields below it. For a TLS connection, rbuf holds DECRYPTED bytes;
     * response plaintext is encrypted into the session and its ciphertext
     * collected in cout, which this connection owns until it is sent. */
    march_tls_session_t *tls;
    char         *cout;
    size_t        cout_len, cout_pos, cout_cap;
    void         *pipeline;              /* the accepting listener's pipeline */
    int           h3;                    /* HTTP/3 answers for its port too: say so (Alt-Svc) */
    /* The client's address from accept(): a sockaddr_in or sockaddr_in6. */
    struct sockaddr_in6 peer;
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

    /* ── A batch running on a green thread (march_http_evloop.c) ─────── */
    /* busy: the connection's current batch of requests is running in its
     * handlers on a green thread; the loop leaves the connection alone until
     * the results come back (evloop_finish_job). Events that arrive meanwhile
     * are remembered: read_pending (more bytes, or TLS input, to read) and
     * close_pending (EOF/error: close once the results are back, since the
     * green thread still holds this connection's Conns). */
    int           busy;
    int           read_pending;
    int           close_pending;

    /* ── HTTP/2 (march_http_evloop.c, march_h2_conn.c) ───────────────── */
    /* protos: the accepting listener's protocol list (march_tls_session.h
     * packing).  h2_mode: 0 HTTP/1.1; 1 not decided yet (a listener that
     * offers HTTP/2: waiting for ALPN, or sniffing the cleartext preface);
     * 2 HTTP/2, driven by [h2]; 3 HTTP/2 finished: our side is shut and
     * the loop discards what the peer still sends until it closes (a close
     * with unread bytes would reset the connection, destroying our last
     * frames before the peer reads them). */
    uint32_t      protos;
    int           h2_mode;
    struct march_h2_conn *h2;   /* freed by the event loop (close_conn) */
    /* What its jobs see of it.  mux.jobs counts those parked on green threads
     * (the connection is never `busy`: it keeps reading and starting jobs).  A
     * close while any is out only sets close_pending and stops the
     * connection's events; the last job back closes it, since the jobs hold
     * its Conns. */
    march_mux_t   mux;
    /* The thread's list of HTTP/2 connections (those with an [h2]): a
     * stopping loop says GOAWAY to each and sees them out. */
    conn_state_t *h2_next, *h2_prev;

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

/* Read whatever has arrived into c->rbuf (decrypted, over TLS, after the
 * handshake), with no HTTP/1.1 parsing: the HTTP/2 path and preface
 * sniffing.  IO_COMPLETE: the transport is up and bytes may be in rbuf
 * (c->read_more set if a full buffer cut the read short); IO_PARTIAL: the TLS
 * handshake is not finished, or nothing arrived; IO_ERROR: closed or failed. */
io_result_t march_recv_raw(conn_state_t *c);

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
 * a fresh one if the list is empty.  The returned object is zeroed. */
conn_state_t *conn_state_alloc(void);

/* Return a conn_state_t to the calling thread's free-list for reuse (its
 * buffers freed), or to malloc when the list already holds
 * CONN_FREE_LIST_MAX.  Any parked results must already be released. */
void conn_state_free(conn_state_t *c);
/* A loop thread is ending: free the states it kept for its next connections. */
void conn_state_thread_done(void);

/* Free c->rbuf if it holds no unconsumed bytes (the connection is idle).
 * Called once the requests from a read have all been served. */
void conn_state_read_drained(conn_state_t *c);

/* Make sure c->wbuf (CONN_BATCH_IOV_MAX iovecs), c->pending_release
 * (EVLOOP_PIPELINE_BATCH slots) and c->scratch_snap
 * (MARCH_RESPONSE_SCRATCH_SIZE bytes) exist; 0 ok, -1 out of memory. */
int conn_state_reserve_write(conn_state_t *c);

/* Free the write block once a deferred write has drained (wbuf_count and
 * wbuf_pos are reset).  The next deferred write allocates a fresh one. */
void conn_state_write_drained(conn_state_t *c);

/* Park one handler result until the connection's deferred write drains:
 * 0 ok, -1 without a write block (reserve it first) or with every slot
 * taken.  The slots live in the write block. */
int conn_state_park_pending(conn_state_t *c, void *conn);

/* ── Returning freed memory to the OS ─────────────────────────────────── */

/* Count bytes of connection memory freed outside the steady state (grown
 * read buffers, write blocks, connection objects past the pool). */
void march_http_note_freed(size_t bytes);

/* Called by a loop thread about to block: if enough connection memory has
 * been freed since the last time, and at least a second has passed, ask
 * malloc to hand its empty pages back to the OS (macOS
 * malloc_zone_pressure_relief, glibc malloc_trim), and have every loop
 * thread collect its own mimalloc heap (mi_collect) the next time it is
 * about to block.  After a burst of
 * connections ends, resident memory then falls back instead of staying at
 * the peak.  Cheap when there is nothing to do. */
void march_http_maybe_release_memory(void);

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

/* The canned answer to a request the parser refused (a negative result of
 * march_http_parse_pipelined): 400 Bad Request, or 501 Not Implemented for
 * an unsupported Transfer-Encoding.  Both say `Connection: close`. */
const char *march_http_reject_response(int parse_result, size_t *len);

/* Set fd to O_NONBLOCK.  Returns 0 on success, -1 on error. */
int march_set_nonblocking(int fd);
