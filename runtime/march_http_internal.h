/* runtime/march_http_internal.h — Shared internals between march_http.c and
 * march_http_evloop.c.
 *
 * NOT part of the public API.  Only include from the HTTP implementation files.
 */
#pragma once

#include "march_http_parse_simd.h"
#include "march_http_response.h"
#include "march_runtime.h"
#include "march_dispatch.h"
#include <ctype.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* listen() backlog for the HTTP servers' listening sockets.  The kernel
 * clamps it to its own limit (net.core.somaxconn on Linux, kern.ipc.somaxconn
 * on macOS), so asking for the most a backlog can be lets an operator raise
 * that limit without rebuilding.  It was 1024, which under a burst of new
 * connections (a load test opening thousands at once, or a restart with
 * clients reconnecting) drops SYNs once 1024 are waiting to be accepted, even
 * on a host tuned for more: those clients then wait a SYN retransmit, 1 s or
 * more, for a server that is idle. */
#define MARCH_HTTP_LISTEN_BACKLOG 65535

/* Closure function pointer: fn(closure, arg) → result. */
typedef void *(*closure_fn_t)(void *clo, void *arg);

/* Run one request through the pipeline closure (the caller supplies the
 * closure reference the apply-fn consumes).  The pipeline and its plugs are
 * closures built at boot, and a closure runs the code of the epoch that
 * created it, so without this a hot deploy would never reach request
 * handling.  Each request is fresh work instead (march_work_fresh_enter):
 * boundary calls go to the newest version whose ABI matches.
 *
 * A handler that panics returns NULL: every caller answers that with a 500
 * and closes the connection, and the server goes on serving.  Before, the
 * panic exited the process, so one bad request took every connection down
 * with it.  The panic is logged on stderr; what the handler had allocated
 * leaks (march_call_catching). */
void march_http_log_handler_panic(void *msg);
static inline void *march_http_call_pipeline(closure_fn_t fn, void *pipeline,
                                             void *conn) {
    void *mark = march_frame_mark();
    int fresh = march_work_fresh_enter();
    void *msg = NULL;
    void *result = march_call_catching(fn, pipeline, conn, &msg);
    if (fresh) march_frame_unwind(mark);
    if (msg) march_http_log_handler_panic(msg);
    return result;
}

/* ── Releasing handler results ────────────────────────────────────────
 * The pipeline returns a Conn the runtime only reads (status, headers, body)
 * before writing the response; it never owned a way to free it: march_decrc
 * is shallow (free one cell, orphan the children), and `assigns`/`upgrade`
 * can hold arbitrary March values no C walk can shape.  So HttpServer.listen
 * hands the runtime a compiled `Conn -> Unit` closure whose body is the
 * synthesized deep drop (lib/tir/drop.ml), and every server path calls it on
 * each result once the response bytes are out of the iovecs — after a
 * completed writev, or when a deferred write drains/the connection closes.
 * Before this, every request leaked the result record and its strings
 * (~0.5 KiB; forgepm at 800 req/s grew 400 MB/min).  NULL = no releaser
 * (no caller passes NULL any more), which restores the old leak rather
 * than crashing.  spawn_n passes the releaser too, since 2026-12-14. */
extern void *g_march_http_release_clo;
void march_http_release_conn(void *conn);
/* spawn_n: tell the parent the port is bound (no-op outside spawn_n). */
void march_http_signal_ready(void);
static inline void march_http_release_conns(void **conns, int *n) {
    for (int i = 0; i < *n; i++) march_http_release_conn(conns[i]);
    *n = 0;
}

/* Build an empty March List (Nil tag=0).  Used for empty headers lists. */
static inline void *make_nil(void) { return march_alloc(16); }

/* ── WebSocket helpers (used by both march_http.c and march_http_evloop.c) ── */

/* Case-insensitive strncmp. */
static inline int istrncmp_ws(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        int ca = tolower((unsigned char)a[i]);
        int cb = tolower((unsigned char)b[i]);
        if (ca != cb) return ca - cb;
        if (ca == '\0') return 0;
    }
    return 0;
}

/* Walk a March List(Header) and return the String value of the
 * Sec-WebSocket-Key header, or NULL if not present.
 * Header layout: [rc|tag|name_ptr@16|value_ptr@24], List cell [rc|tag@8|head@16|tail@24]. */
static inline void *find_ws_key_header(void *headers) {
    void *cur = headers;
    while (cur) {
        int32_t tag = *(int32_t *)((char *)cur + 8);
        if (tag == 0) break;  /* Nil */
        void *hdr  = *(void **)((char *)cur + 16);
        void *tail = *(void **)((char *)cur + 24);
        march_string *hname = *(march_string **)((char *)hdr + 16);
        if (hname->len == 17 &&
            istrncmp_ws(hname->data, "sec-websocket-key", 17) == 0) {
            return *(void **)((char *)hdr + 24);  /* value */
        }
        cur = tail;
    }
    return NULL;
}

/* Invoke a March closure with one argument.
 * March closure layout: [rc(8)|tag(4)|pad(4)|fn_ptr(8)|captures...]
 * Calling convention: fn_ptr(closure, arg). */
static inline void *call_closure1(void *clo, void *arg) {
    typedef void *(*clo_fn1_t)(void *, void *);
    clo_fn1_t fn = *(clo_fn1_t *)((char *)clo + 16);
    return fn(clo, arg);
}

/* Build a March Conn heap object directly from a parsed SIMD request.
 * This is the fast path that avoids the intermediate Ok(tuple(...)) allocation
 * used by the legacy march_http_parse_request() path. */
void *march_conn_from_parsed(const march_http_request_t *req,
                              const char *buf, size_t buf_len,
                              void *sock);

/* The same from an HTTP/2 request (march_h2_conn.h); [r] may be freed after. */
struct march_h2_request;
void *march_conn_from_h2(const struct march_h2_request *r, void *sock);

/* A connection's Socket (HttpServer.Conn field 0): a TCP_BORROWED handle
 * box over [fd], made once per connection and shared, one reference per
 * Conn, by every Conn built from it (march_conn_from_parsed). When the
 * connection ends, march_http_conn_sock_done closes it and drops the
 * server's reference; call it before close(fd). */
struct sockaddr;
#define MARCH_HTTP_V1 1                /* HTTP/1.x */
#define MARCH_HTTP_V2 2
#define MARCH_HTTP_V3 3
/* [peer], [tls] and [version] are what HttpServer.peer_addr, scheme and
 * http_version answer for every Conn over the box; they never change. A
 * [peer] that is not an INET address (AF_UNSPEC) reads "". */
void *march_http_conn_sock(int fd, const struct sockaddr *peer, int tls, int version);
void march_http_conn_sock_done(void *sock);
/* The same close for a connection whose fd is handed on (to a WebSocket
 * thread), not closed: no drain, no shutdown. */
void march_http_conn_sock_handoff(void *sock);

/* ── Upgraded WebSockets (march_http_evloop.c) ──
 * march_ws_spawn_handler starts the handler of an upgraded connection: a
 * green thread (march_sched_spawn), or a detached OS thread when
 * MARCH_WS_OS_THREADS=1 (march_ws_os_threads, read once).  On success (0)
 * it owns [fd], [tls] (wss://, already mts_ws_begin'd), one reference to
 * [ws_closure] and the malloc'd [key]: it sends the 101, runs the closure
 * and closes the connection.  On failure (-1) the caller still owns them.
 * march_ws_wake_all, for a stopping server, shuts down the socket of every
 * green handler still running so it returns. */
typedef struct march_tls_session march_tls_session_t;

/* A handler can write hints through this context while it owns the response
 * slot. The flush callback drains any preceding pipelined responses first. */
typedef struct march_http_hints {
    void *sock;
    int fd;
    march_tls_session_t *tls;
    int (*flush)(void *);
    void *flush_arg;
    int failed;
} march_http_hints_t;

void *march_http_call_request(closure_fn_t fn, void *pipeline, void *conn,
                              march_http_hints_t *hints);
int march_http_write_iov(int fd, march_tls_session_t *tls,
                         struct iovec *iov, int n);
void march_http_snapshot_scratch(struct iovec *iov, int n, char *snapshot,
                                 size_t used);

int  march_ws_os_threads(void);
int  march_ws_spawn_handler(int fd, march_tls_session_t *tls, void *ws_closure,
                            char *key, size_t key_len);
void march_ws_wake_all(void);

/* Detect keep-alive from a parsed SIMD request (HTTP version + Connection hdr).
 * Returns 1 for keep-alive, 0 for close. */
int march_detect_keep_alive_simd(const march_http_request_t *req);

static inline int march_http_request_is_head(const march_http_request_t *req) {
    return req->method_len == 4 && memcmp(req->method, "HEAD", 4) == 0;
}

/* Send an HTTP response with a Connection: keep-alive or close header.
 * Uses the zero-copy march_response_t builder + writev.
 * Returns 0 on success, -1 on error. */
int march_send_response_with_ka(int fd, int64_t status, void *headers,
                                 void *body, int keep_alive, int head_only);

void march_http_send_handler_error(int fd, int head_only);

/* Process one parsed request through the March pipeline and send the response.
 * Returns: 1 = keep going, 0 = close connection, -1 = error. */
int march_process_one_request(int fd, void *sock, void *pipeline, closure_fn_t fn,
                               const march_http_request_t *req,
                               const char *buf, size_t buf_len);

/* Build a response into *resp using the zero-copy builder.
 * resp->iov_count is reset to 0 (via march_response_clear_no_free before the
 * call); resp->scratch_used carries forward so iovecs from multiple pipelined
 * responses share the TLS scratch buffer without overlap.
 * Use the batch pattern: init bresp once, call clear_no_free + this per req,
 * accumulate iovecs into batch_iov[], then writev the entire batch at once.
 * alt_svc: an Alt-Svc value to send unless [headers] has one of its own (a
 * string that lives as long as the process), or NULL. */
void march_populate_response_ka(march_response_t *resp,
                                 int64_t status, void *headers,
                                 void *body, int keep_alive, int head_only,
                                 const char *alt_svc);
