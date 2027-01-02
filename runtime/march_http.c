/* runtime/march_http.c — HTTP and WebSocket C runtime builtins for March.
 *
 * Implements TCP listen/accept/recv/send/close, HTTP request parsing and
 * response serialization, a thread-per-connection HTTP server accept loop,
 * and WebSocket handshake, frame recv/send, and select.
 *
 * All March heap objects use the standard layout:
 *   offset  0: int64_t  rc   (reference count)
 *   offset  8: int32_t  tag
 *   offset 12: int32_t  pad
 *   offset 16+: fields (each 8 bytes, int64_t or pointer)
 *
 * march_string:
 *   offset  0: int64_t  rc
 *   offset  8: int64_t  len
 *   offset 16: char     data[]   (null-terminated)
 */
#include "march_http.h"
#include "march_https.h"
#define MARCH_TLS_VIA_OPS     /* TLS through g_march_tls_ops: see march_tls_ops.h */
#include "march_tls_ops.h"
#include "march_http_internal.h"
#include "march_http_io.h"
#include "march_preempt.h"
#include "march_scheduler.h"   /* march_sched_wait_fd: park a green thread on a socket */
#include "march_reclaim.h"     /* march_reclaim_block_begin/end around the blocking listen */
#include "march_http_parse_simd.h"
#include "march_http_response.h"
#include "march_h2_conn.h"

/* ── SIMD HTTP parser feature gate ────────────────────────────────────
 * Define MARCH_HTTP_DISABLE_SIMD to force the legacy scalar parser path.
 * By default the SIMD parser (march_http_parse_simd.c) is used; it falls
 * back to scalar automatically on non-SSE4.2 CPUs.
 */
#if !defined(MARCH_HTTP_DISABLE_SIMD)
#  define MARCH_HTTP_USE_SIMD 1
#endif

#include <sys/socket.h>
#include <sys/un.h>
#include <sys/select.h>
#include <poll.h>
#include <time.h>
#include <sys/uio.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <poll.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <unistd.h>
#include <sys/wait.h>
#include <errno.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <ctype.h>
#include <limits.h>
#include <time.h>
#include <alloca.h>
#if defined(__ARM_NEON)
#  include <arm_neon.h>       /* ws_unmask */
#elif defined(__SSE2__)
#  include <emmintrin.h>      /* ws_unmask */
#endif
#if defined(__linux__)
#  include <sys/sendfile.h>
#endif

/* Forward declarations for sha1 and base64 (defined in sha1.c / base64.c) */
void sha1(const uint8_t *msg, size_t len, uint8_t out[20]);
int  base64_encode(const uint8_t *in, size_t len, char *out, size_t out_sz);

/* The SIGUSR1 guard used by every blocking call below lives in march_preempt.h;
 * its header comment explains why each one needs it — including why a read
 * DEADLINE is defeated without it, which is not obvious. */

/* ── Read deadlines ────────────────────────────────────────────────────
 * Two different mechanisms, for two different jobs.  They are NOT
 * interchangeable, and picking the wrong one is how you get a timeout that
 * silently does nothing:
 *
 *   march_wait_readable() — poll(POLLIN) with a millisecond budget, used to
 *     bound a single recv() on a PLAIN socket.  It mutates no fd state, so a
 *     per-call timeout leaks nothing into subsequent reads.  It CANNOT bound
 *     a TLS read: OpenSSL may need several socket reads to complete one
 *     record, and may already hold buffered plaintext that poll() cannot see.
 *
 *   SO_RCVTIMEO (march_tcp_set_recv_timeout) — a persistent property of the
 *     fd, and the only one of the two that reaches SSL_connect()/SSL_read(),
 *     which is why a TLS client that must survive a peer going silent has to
 *     set it on the fd BEFORE the handshake.
 *
 * MARCH_RECV_TIMEOUT_MSG is a contract between this file and stdlib/socket.march,
 * which matches it exactly to build Socket.RecvTimeout.  Changing the spelling
 * here without changing it there degrades every timeout back into a generic
 * RecvFailed — silently.  test_socket_timeout.ml asserts on it for that reason. */
#ifndef MARCH_RECV_TIMEOUT_MSG
#define MARCH_RECV_TIMEOUT_MSG "recv: timed out"
#endif

/* Milliseconds on CLOCK_MONOTONIC, for deadlines spanning several syscalls. */
/* march_now_ms: the scheduler's (march_scheduler.h), CLOCK_MONOTONIC ms --
 * the same clock march_sched_wait_fd's deadlines are on. */

/* Wait until fd is readable or timeout_ms elapses.
 * Returns 1 = readable, 0 = timed out, -1 = poll error (errno set).
 * timeout_ms <= 0 means "no deadline" and blocks indefinitely. */
static int march_wait_readable(int fd, int64_t timeout_ms) {
    /* Parks the green thread (march_sched_wait_fd) rather than poll()ing on
     * the scheduler thread: a waiting reader no longer costs an OS thread.
     * Callers must NOT hold the preempt mask across this -- see the note on
     * march_sched_wait_fd; mask around the recv() that follows instead. */
    int64_t deadline = timeout_ms > 0 ? march_now_ms() + timeout_ms : 0;
    return march_sched_wait_fd(fd, 0, deadline);
}

/* ── Per-fd socket-option memo ────────────────────────────────────────
 * Two socket options used to cost a syscall on every read or write:
 *
 *   FDF_RCVTIMEO — "SO_RCVTIMEO may be set on this fd".  recv_exact and
 *     recv_chunk turn the fd's SO_RCVTIMEO into a scheduler deadline, which
 *     meant a getsockopt() per call (Depot does two recv_exact per Postgres
 *     message).  The only writer of SO_RCVTIMEO in the runtime is
 *     march_tcp_set_recv_timeout, which sets this bit before the setsockopt
 *     and clears it only after a successful clear.  With the bit CLEAR the fd
 *     has no timeout and the getsockopt is skipped; with it SET the kernel is
 *     still asked, so the bit is a hint that can only cost a syscall, never
 *     return a wrong deadline.  A stale bit on a reused fd number therefore
 *     wastes one getsockopt per read and nothing more; tcp_connect and accept
 *     clear it anyway (fd_flags_created), and accept copies the listener's
 *     bit because an accepted socket inherits the listener's SO_RCVTIMEO.
 *
 *   FDF_NOSIGPIPE — "SO_NOSIGPIPE is set on this fd" (macOS/BSD; Linux uses
 *     MSG_NOSIGNAL per call and never reads it).  Unlike the hint above, a
 *     stale SET bit would skip the setsockopt on a fresh socket, so every
 *     socket-creation site in this file clears it (fd_flags_created) and sets
 *     the option at once.  The other creator whose fds reach send_all_parked
 *     is the event-loop HTTP server's accept (march_http_evloop.c); every
 *     server entry point ignores SIGPIPE process-wide first
 *     (march_http_server_listen), so a stale bit there cannot raise one.
 *
 * Keyed by fd number, relaxed atomics: each entry is one independent byte.
 * fds at or above FD_FLAG_SLOTS fall back to the syscall every time. */
#define FD_FLAG_SLOTS 65536
#define FDF_NOSIGPIPE 0x1
#define FDF_RCVTIMEO  0x2
static _Atomic uint8_t g_fd_flags[FD_FLAG_SLOTS];

static inline int fd_flag_slot(int fd) { return fd >= 0 && fd < FD_FLAG_SLOTS; }

static inline uint8_t fd_flags_get(int fd) {
    return fd_flag_slot(fd)
        ? atomic_load_explicit(&g_fd_flags[fd], memory_order_relaxed)
        : (uint8_t)(FDF_RCVTIMEO);   /* unknown: ask the kernel, set NOSIGPIPE */
}

static inline void fd_flags_set(int fd, uint8_t f) {
    if (fd_flag_slot(fd)) atomic_fetch_or_explicit(&g_fd_flags[fd], f, memory_order_relaxed);
}

static inline void fd_flags_clear(int fd, uint8_t f) {
    if (fd_flag_slot(fd)) atomic_fetch_and_explicit(&g_fd_flags[fd], (uint8_t)~f, memory_order_relaxed);
}

/* Suppress SIGPIPE on writes to fd, once per socket on macOS/BSD. */
static inline void fd_ensure_nosigpipe(int fd) {
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
    if (fd_flags_get(fd) & FDF_NOSIGPIPE) return;
    int one = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one) == 0)
        fd_flags_set(fd, FDF_NOSIGPIPE);
#else
    (void)fd;
#endif
}

/* A socket-creation site just got [fd] (socket()/accept()): forget whatever
 * the number's previous owner left in the memo, and set SO_NOSIGPIPE now so
 * the first write need not.  [inherit] is the creating listener's flags
 * (accept) or 0. */
static void fd_flags_created(int fd, uint8_t inherit) {
    if (fd_flag_slot(fd))
        atomic_store_explicit(&g_fd_flags[fd], (uint8_t)(inherit & FDF_RCVTIMEO),
                              memory_order_relaxed);
    fd_ensure_nosigpipe(fd);
}

/* The fd's SO_RCVTIMEO as an absolute march_now_ms deadline, 0 when none.
 * Skips the getsockopt when the memo says no timeout was ever set. */
static int64_t fd_rcvtimeo_deadline(int fd) {
    if (!(fd_flags_get(fd) & FDF_RCVTIMEO)) return 0;
    struct timeval tv;
    socklen_t tvlen = sizeof tv;
    if (getsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, &tvlen) == 0
            && (tv.tv_sec > 0 || tv.tv_usec > 0))
        return march_now_ms() + (int64_t)tv.tv_sec * 1000 + tv.tv_usec / 1000;
    return 0;
}

/* ── Helpers ─────────────────────────────────────────────────────────── */

/* Build a Result(Ok) value: tag=0, one pointer field. */
static void *make_ok(void *value) {
    void *r = march_alloc(16 + 8);
    /* tag stays 0 = Ok */
    *(void **)((char *)r + 16) = value;
    return r;
}

/* Build a Result(Err) value: tag=1, one pointer field (string). */
static void *make_err(const char *msg) {
    void *s = march_string_lit(msg, (int64_t)strlen(msg));
    void *r = march_alloc(16 + 8);
    *(int32_t *)((char *)r + 8) = 1;          /* tag = 1 (Err) */
    *(void **)((char *)r + 16) = s;
    return r;
}

/* Build a March Unit value (just a header, tag=0, no fields). */
/* The unit value () is not a heap object: compiled code passes it as a
 * non-heap word, and mk_ok_unit (march_runtime.c) stores 0 for Ok(()) too.
 * This used to march_alloc(16) a cell, which nothing ever released — the
 * compiler types the Ok payload as Unit, so no drop path touches it — leaking
 * one object per tcp_send_all / tcp_set_recv_timeout call: one per Postgres
 * message depot sends, a steady leak in an idle conduit worker. */
static void *make_unit(void) {
    return NULL;
}

/* Build a March List Cons node: tag=1, field0=head, field1=tail. */
static void *make_cons(void *head, void *tail) {
    void *c = march_alloc(16 + 16);
    *(int32_t *)((char *)c + 8) = 1;           /* tag = 1 (Cons) */
    *(void **)((char *)c + 16) = head;
    *(void **)((char *)c + 24) = tail;
    return c;
}

/* Build a Bytes(String) wrapper value from raw bytes.  Matches the March
 * stdlib `type Bytes = Bytes(String)` layout: a 24-byte wrapper whose single
 * field at offset 16 points to a march_string {rc,tag,pad,len,data[]}.
 *
 * This replaced a per-byte cons-cell builder (~32 bytes of heap per byte of
 * payload, plus a full spine walk on every Bytes.get).  See
 * specs/plans/2026-08-10-array-backed-bytes-design.md. */
static void *make_bytes_from_raw(const uint8_t *data, int64_t len) {
    void *s = march_string_lit((const char *)data, len);
    void *b = march_alloc(16 + 8);
    /* tag stays 0 = Bytes ctor */
    ((march_hdr *)b)->pad = march_bytes_type_id();
    *(void **)((char *)b + 16) = s;
    return b;
}

/* Build a Header(String, String) value: single constructor (tag=0),
 * two pointer fields (name, value). */
static void *make_header(void *name, void *value) {
    void *h = march_alloc(16 + 16);
    /* tag stays 0 — Header has only one constructor */
    *(void **)((char *)h + 16) = name;
    *(void **)((char *)h + 24) = value;
    return h;
}

/* Build a tuple of 4 pointers.  Tag=0 (tuple has no variants). */
static void *make_tuple4(void *a, void *b, void *c, void *d) {
    void *t = march_alloc(16 + 32);
    *(void **)((char *)t + 16) = a;
    *(void **)((char *)t + 24) = b;
    *(void **)((char *)t + 32) = c;
    *(void **)((char *)t + 40) = d;
    return t;
}

/* Case-insensitive strncmp (local alias; istrncmp_ws is in march_http_internal.h). */
static int istrncmp(const char *a, const char *b, size_t n) {
    return istrncmp_ws(a, b, n);
}

/* ── TCP builtins ─────────────────────────────────────────────────────── */

/* The IPv4 address HTTP servers bind to: INADDR_ANY until
 * http_server_bind_host sets it (network byte order).  Read by every listen
 * path: tcp_listen_raw here and create_reuseport_listener in the event loop. */
in_addr_t march_http_bind_addr = INADDR_ANY;

/* http_server_bind_host(host) -> Unit: later listens bind to `host`, a
 * dotted IPv4 address such as "127.0.0.1".  Panics on anything else. */
void march_http_server_bind_host(void *host_ptr) {
    march_string *hs = (march_string *)host_ptr;
    char buf[64];
    size_t n = hs ? (size_t)hs->len : 0;
    if (n >= sizeof(buf)) n = sizeof(buf) - 1;
    if (hs) memcpy(buf, hs->data, n);
    buf[n] = 0;
    struct in_addr a;
    if (inet_pton(AF_INET, buf, &a) != 1) {
        char msg[128];
        int k = snprintf(msg, sizeof(msg), "bind_host: not an IPv4 address: %s", buf);
        march_panic_user(march_string_lit(msg, k));
        return;
    }
    march_http_bind_addr = a.s_addr;
}

/* Raw helpers used by the internal HTTP server loop (not called from March). */
static int64_t tcp_listen_raw(int64_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int opt = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family      = AF_INET;
    addr.sin_addr.s_addr = march_http_bind_addr;
    addr.sin_port        = htons((uint16_t)port);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd); return -1;
    }
    if (listen(fd, MARCH_HTTP_LISTEN_BACKLOG) < 0) {
        close(fd); return -1;
    }
    return (int64_t)fd;
}

/* tcp_accept_raw's result when [deadline_ms] passed with nothing pending. */
#define TCP_ACCEPT_TIMED_OUT (-2)

static int64_t tcp_accept_raw_until(int64_t listen_fd, int64_t deadline_ms) {
    struct sockaddr_in client_addr;
    socklen_t len = sizeof(client_addr);
    /* Park until a connection is pending (readable listener), so a green
     * thread waiting in accept does not hold its scheduler thread; the accept()
     * itself then returns at once.  Off a green thread this is a plain poll(),
     * which is what the HTTP server's select()-gated caller effectively did.
     * deadline_ms 0 waits for ever; otherwise TCP_ACCEPT_TIMED_OUT once it
     * passes (march_now_ms clock). */
    for (;;) {
        int ready = march_sched_wait_fd((int)listen_fd, 0, deadline_ms);
        if (ready == MARCH_FDWAIT_TIMEOUT) return TCP_ACCEPT_TIMED_OUT;
        if (ready < 0) return -1;
        /* Readiness is a hint that can be stale; a blocking accept() on a
         * listener with nothing pending would hold the thread.  Confirm with a
         * zero-timeout poll and go back to waiting if it was stale. */
        struct pollfd pfd = { (int)listen_fd, POLLIN, 0 };
        int rc;
        /* Every errno below goes through march_errno_now(): the wait above
         * parked, so on glibc a direct `errno` here can be the errno of the
         * scheduler thread this green thread left (see march_scheduler.h). */
        do { rc = poll(&pfd, 1, 0); } while (rc < 0 && march_errno_now() == EINTR);
        if (rc < 0) return -1;
        if (rc == 0) continue;
        int fd;
        int aerr = 0;
        do {
            fd = accept((int)listen_fd, (struct sockaddr *)&client_addr, &len);
            aerr = fd < 0 ? march_errno_now() : 0;
        } while (fd < 0 && aerr == EINTR);
        if (fd < 0 && (aerr == EAGAIN || aerr == EWOULDBLOCK)) continue;
        if (fd >= 0) {
            march_handle_fd_accepted(fd);
            fd_flags_created(fd, fd_flags_get((int)listen_fd));
        }
        return (int64_t)fd;
    }
}

static int64_t tcp_accept_raw(int64_t listen_fd) {
    return tcp_accept_raw_until(listen_fd, 0);
}

/* March-callable versions: return Result(Int, String) like tcp_connect.
 * The Int payload is pre-tagged with (n<<1)|1 per the uniform tagging scheme. */
void *march_tcp_listen(int64_t port) {
    int64_t fd = tcp_listen_raw(port);
    if (fd < 0) {
        void *s = march_string_lit("tcp_listen: bind failed", 23);
        void *r = march_alloc(24);
        ((march_hdr *)r)->tag = 1; /* Err */
        *(void **)((char *)r + 16) = s;
        return r;
    }
    void *ok_obj = march_alloc(24);
    /* tag stays 0 = Ok */
    *(int64_t *)((char *)ok_obj + 16) = (fd << 1) | 1;
    return ok_obj;
}

void *march_tcp_accept(int64_t listen_fd) {
    int64_t fd = tcp_accept_raw(listen_fd);
    if (fd < 0) {
        void *s = march_string_lit("tcp_accept: accept failed", 25);
        void *r = march_alloc(24);
        ((march_hdr *)r)->tag = 1; /* Err */
        *(void **)((char *)r + 16) = s;
        return r;
    }
    void *ok_obj = march_alloc(24);
    /* tag stays 0 = Ok */
    *(int64_t *)((char *)ok_obj + 16) = (fd << 1) | 1;
    return ok_obj;
}

/* tcp_accept_timeout(listen_fd, timeout_ms): tcp_accept, giving up after
 * [timeout_ms] with nothing pending -- Err("tcp_accept: timed out"). A
 * timeout_ms <= 0 waits for ever, as tcp_accept does. The session role runner
 * uses it so a listening role does not wait for ever on a peer that never
 * starts (specs/progress/2026-09-18-session-accept-deadline.md). */
void *march_tcp_accept_timeout(int64_t listen_fd, int64_t timeout_ms) {
    int64_t deadline = timeout_ms > 0 ? march_now_ms() + timeout_ms : 0;
    int64_t fd = tcp_accept_raw_until(listen_fd, deadline);
    if (fd < 0) {
        void *s = fd == TCP_ACCEPT_TIMED_OUT
            ? march_string_lit("tcp_accept: timed out", 21)
            : march_string_lit("tcp_accept: accept failed", 25);
        void *r = march_alloc(24);
        ((march_hdr *)r)->tag = 1; /* Err */
        *(void **)((char *)r + 16) = s;
        return r;
    }
    void *ok_obj = march_alloc(24);
    /* tag stays 0 = Ok */
    *(int64_t *)((char *)ok_obj + 16) = (fd << 1) | 1;
    return ok_obj;
}

/* Return the local (bound) TCP port of a socket fd — the OS-assigned port when
 * the socket was listened on port 0. Lets a test bind an ephemeral port and
 * then hand it to an in-process client, so two concurrent runs on a shared host
 * never collide on a fixed port. Result(Int, String); the Int is pre-tagged. */
void *march_tcp_local_port(int64_t fd) {
    struct sockaddr_in addr;
    socklen_t len = sizeof(addr);
    if (getsockname((int)fd, (struct sockaddr *)&addr, &len) < 0) {
        void *s = march_string_lit("tcp_local_port: getsockname failed", 34);
        void *r = march_alloc(24);
        ((march_hdr *)r)->tag = 1; /* Err */
        *(void **)((char *)r + 16) = s;
        return r;
    }
    int64_t port = (int64_t)ntohs(addr.sin_port);
    void *ok_obj = march_alloc(24);
    /* tag stays 0 = Ok */
    *(int64_t *)((char *)ok_obj + 16) = (port << 1) | 1;
    return ok_obj;
}

/* Per-thread accumulation buffer for march_tcp_recv_http().
 * Allocated on first use and grown as needed; never freed (worker threads
 * are long-lived, OS reclaims memory on exit).  Reused across requests on
 * the same keep-alive connection — eliminates the malloc/realloc on the
 * hot path once the buffer has stabilised at the typical request size. */
typedef struct { char *buf; size_t cap; } recv_buf_t;
static _Thread_local recv_buf_t tl_recv_buf;

/* Grow tl_recv_buf to at least `needed` bytes.
 * Returns the buffer pointer on success, NULL on OOM.
 * On OOM the old buffer (and its contents) remain valid. */
static char *recv_buf_grow(size_t needed) {
    recv_buf_t *rb = &tl_recv_buf;
    if (needed <= rb->cap) return rb->buf;
    size_t new_cap = rb->cap ? rb->cap * 2 : 4096;
    while (new_cap < needed) new_cap *= 2;
    char *nb = realloc(rb->buf, new_cap);
    if (!nb) return NULL;
    rb->buf = nb;
    rb->cap = new_cap;
    return nb;
}

/* Receive a complete HTTP request (headers + body) from fd.
 * Uses a thread-local accumulation buffer that is reused across requests
 * on the same keep-alive connection — no malloc on the hot path after the
 * first request per thread.  Body allocation is still per-request (variable
 * size, and the data is copied into the result string anyway).
 * Returns a march_string* on success, or NULL on error/close/timeout. */
void *march_tcp_recv_http(int64_t fd, int64_t max_bytes) {
    int sock = (int)fd;
    char readbuf[16384];

    /* Phase 1: accumulate into the thread-local buffer until \r\n\r\n. */
    size_t hdr_len  = 0;   /* bytes written into tl_recv_buf so far */
    int    found_end = 0;
    size_t hdrs_end  = 0;  /* offset of first byte AFTER \r\n\r\n */

    while (!found_end && (int64_t)hdr_len < max_bytes) {
        ssize_t n = recv(sock, readbuf, sizeof(readbuf), 0);
        if (n <= 0) return make_err("tcp_recv_http: connection closed before response headers");

        char *buf = recv_buf_grow(hdr_len + (size_t)n);
        if (!buf) return make_err("tcp_recv_http: out of memory growing header buffer");
        memcpy(buf + hdr_len, readbuf, (size_t)n);
        hdr_len += (size_t)n;

        /* Scan for \r\n\r\n; start 3 bytes before the new data to handle
         * sequences that straddle two reads. */
        size_t scan_from = (hdr_len > (size_t)n + 3) ? hdr_len - (size_t)n - 3 : 0;
        for (size_t i = scan_from; i + 3 < hdr_len; i++) {
            if (buf[i] == '\r' && buf[i+1] == '\n' &&
                buf[i+2] == '\r' && buf[i+3] == '\n') {
                found_end = 1;
                hdrs_end  = i + 4;
                break;
            }
        }
    }
    if (!found_end) return make_err("tcp_recv_http: response headers exceeded max_bytes without a CRLFCRLF terminator");

    /* Phase 2: find Content-Length.  Temporarily null-terminate at hdrs_end. */
    int64_t content_length = -1;
    {
        char *buf = recv_buf_grow(hdrs_end + 1);
        if (!buf) return make_err("tcp_recv_http: out of memory");
        char saved = buf[hdrs_end];
        buf[hdrs_end] = '\0';
        const char *p = buf;
        while (*p) {
            const char *eol = strstr(p, "\r\n");
            if (!eol) break;
            size_t line_len = (size_t)(eol - p);
            if (istrncmp(p, "content-length:", 15) == 0) {
                const char *val = p + 15;
                while (*val == ' ') val++;
                content_length = (int64_t)strtoll(val, NULL, 10);
                break;
            }
            p = eol + 2;
            if (line_len == 0) break;
        }
        buf[hdrs_end] = saved;
    }

    /* Phase 3: read body.  Already-buffered bytes past hdrs_end are reused. */
    char  *body_buf = NULL;
    size_t body_len = 0;

    if (content_length > 0) {
        int64_t to_read = content_length;
        if ((int64_t)hdrs_end + to_read > max_bytes)
            to_read = max_bytes - (int64_t)hdrs_end;
        if (to_read > 0) {
            body_buf = malloc((size_t)to_read);
            if (!body_buf) return make_err("tcp_recv_http: out of memory allocating body buffer");
            size_t already = hdr_len - hdrs_end;
            if (already > (size_t)to_read) already = (size_t)to_read;
            if (already > 0)
                memcpy(body_buf, tl_recv_buf.buf + hdrs_end, already);
            size_t got = already;
            while ((int64_t)got < to_read) {
                ssize_t n = recv(sock, body_buf + got,
                                 (size_t)(to_read - (int64_t)got), 0);
                if (n <= 0) break;
                got += (size_t)n;
            }
            body_len = got;
        }
    }

    /* Phase 4: build result march_string (header block + body).
     * tl_recv_buf.buf is NOT freed — it is reused by the next request. */
    size_t total = hdrs_end + body_len;
    march_string *result = malloc(sizeof(march_string) + total + 1);
    if (!result) { free(body_buf); return make_err("tcp_recv_http: out of memory allocating result"); }
    atomic_store_explicit((_Atomic int64_t *)&result->rc, 1, memory_order_relaxed);
    result->tag = MARCH_STRING_TAG;
    result->pad = 0;
    result->len = (int64_t)total;
    memcpy(result->data, tl_recv_buf.buf, hdrs_end);
    if (body_buf) {
        memcpy(result->data + hdrs_end, body_buf, body_len);
        free(body_buf);
    }
    result->data[total] = '\0';
    /* Wrap in Ok(...) — the declared type is Result(String, String).  Returning
       a bare march_string (or NULL below) makes the compiled `match … Ok/Err`
       hit neither arm of the boxed Result and panic "non-exhaustive pattern
       match" (only the plain-TCP client path uses this; the TLS path reads
       differently, which is why it went unnoticed). */
    return make_ok(result);
}

/* Send all bytes of a march_string to fd.
 * Returns Ok(Unit) on success, Err(String) on failure. */
/* Write all of [buf]: MSG_DONTWAIT sends, parking (march_sched_wait_fd,
 * writable) when the socket's send buffer is full instead of holding the
 * scheduler thread until the peer drains it.  0 on success; on failure -1
 * with the errno in *out_errno (NULL if the caller does not want it), or -2
 * for a peer that closed.
 *
 * The outcome travels in *out_errno, never through errno: this function parks
 * (march_sched_wait_fd), the green thread can resume on another scheduler
 * thread, and on glibc both a later `errno` read and a later `errno =` write
 * land on the OLD thread's errno (see march_errno_now in march_scheduler.h). */
static int send_all_parked(int fd, const char *buf, size_t remaining,
                           int *out_errno) {
    int dummy_errno;
    if (!out_errno) out_errno = &dummy_errno;
    *out_errno = 0;
    /* A write to a peer that has gone -- or to a socket this process shut
     * down itself, as a session does when its heartbeat gives up on a peer --
     * must fail with EPIPE, not raise SIGPIPE and kill the process.  Linux
     * suppresses the signal per call (MSG_NOSIGNAL); macOS/BSD per socket
     * (SO_NOSIGPIPE), set once per fd (fd_ensure_nosigpipe: at creation by
     * tcp_connect/accept, else on the first write to an fd from elsewhere).
     *
     * No preempt mask around the send: MSG_DONTWAIT means it cannot block,
     * so none of march_preempt.h's reasons apply (see "Exempt" there); the
     * EINTR retry stays. */
    int flags = MSG_DONTWAIT;
#if defined(MSG_NOSIGNAL)
    flags |= MSG_NOSIGNAL;
#endif
    fd_ensure_nosigpipe(fd);
    while (remaining > 0) {
        ssize_t sent = send(fd, buf, remaining, flags);
        int send_errno = sent < 0 ? march_errno_now() : 0;
        if (sent < 0) {
            if (send_errno == EINTR) continue;
            if (send_errno == EAGAIN || send_errno == EWOULDBLOCK) {
                if (march_sched_wait_fd(fd, 1, 0) < 0) { *out_errno = EIO; return -1; }
                continue;
            }
            *out_errno = send_errno;
            return -1;
        }
        if (sent == 0) return -2;
        buf += sent;
        remaining -= (size_t)sent;
    }
    return 0;
}

void *march_tcp_send_all(int64_t fd, void *data) {
    if (!data) return make_err("null data");
    march_string *s = (march_string *)data;
    int send_errno = 0;
    int rc = send_all_parked((int)fd, s->data, (size_t)s->len, &send_errno);
    if (rc == -2) return make_err("send: connection closed");
    if (rc < 0) {
        char errbuf[64];
        snprintf(errbuf, sizeof(errbuf), "send: %s", strerror(send_errno));
        return make_err(errbuf);
    }
    return make_ok(make_unit());
}

void march_tcp_close(int64_t fd) {
    close((int)fd);
}

/* tcp_shutdown(fd): shutdown(SHUT_RDWR) WITHOUT closing.  The one way to end
 * a read another green thread is parked in: close() silently drops the fd's
 * kqueue/epoll registration, so a waiter in march_sched_wait_fd is never
 * woken and the process cannot exit; shutdown makes the fd readable at EOF,
 * the waiter wakes, its recv returns 0.  SessionNode uses it to end the
 * survivors' readers once one peer is gone.  Errors (already closed, not a
 * socket) are deliberately ignored: the caller is tearing down. */
void march_tcp_shutdown(int64_t fd) {
    (void)shutdown((int)fd, SHUT_RDWR);
}

/* The numeric IP in [sa] (an AF_INET or AF_INET6 address of its full size),
 * or "" for any other family. IPv4-mapped IPv6 addresses (::ffff:1.2.3.4)
 * are normalized to plain IPv4 notation. */
static void format_ip(const struct sockaddr *sa, char out[INET6_ADDRSTRLEN]) {
    out[0] = '\0';
    if (sa->sa_family == AF_INET) {
        struct sockaddr_in v4;
        memcpy(&v4, sa, sizeof v4);
        inet_ntop(AF_INET, &v4.sin_addr, out, INET6_ADDRSTRLEN);
    } else if (sa->sa_family == AF_INET6) {
        struct sockaddr_in6 v6;
        memcpy(&v6, sa, sizeof v6);
        inet_ntop(AF_INET6, &v6.sin6_addr, out, INET6_ADDRSTRLEN);
        if (strncmp(out, "::ffff:", 7) == 0 && strchr(out + 7, '.'))
            memmove(out, out + 7, strlen(out + 7) + 1);
    }
}

/* tcp_peer_addr(fd) → String: numeric IP of the connected peer.
 * Returns "" when fd is not a connected INET socket. */
void *march_tcp_peer_addr(int64_t fd) {
    struct sockaddr_storage ss;
    socklen_t len = sizeof(ss);
    char ip[INET6_ADDRSTRLEN];
    if (getpeername((int)fd, (struct sockaddr *)&ss, &len) != 0)
        return march_string_lit("", 0);
    format_ip((const struct sockaddr *)&ss, ip);
    return march_string_lit(ip, (int64_t)strlen(ip));
}

/* tcp_recv_all(fd, max_bytes, timeout_ms) → Result(String, String)
 * Reads until connection closes or max_bytes reached. */
void *march_tcp_recv_all(int64_t fd_arg, int64_t max_bytes, int64_t timeout_ms) {
    int fd = (int)fd_arg;
    /* timeout_ms is a TOTAL deadline for the whole read, not a per-recv one:
     * a peer that dribbles one byte per interval must not be able to hold the
     * caller forever by resetting a per-call timer.  timeout_ms <= 0 keeps the
     * documented "no timeout" meaning and blocks until EOF or max_bytes. */
    int64_t deadline = timeout_ms > 0 ? march_now_ms() + timeout_ms : 0;
    char chunk[65536];
    char *accum = NULL;
    size_t total = 0;
    /* The wait parks the green thread; the recv() after it is MSG_DONTWAIT
     * and so needs no preempt mask (march_preempt.h, "Exempt"). */
    while ((int64_t)total < max_bytes) {
        if (deadline) {
            int64_t remaining = deadline - march_now_ms();
            if (remaining <= 0) {
                free(accum);
                return make_err(MARCH_RECV_TIMEOUT_MSG);
            }
            int ready = march_wait_readable(fd, remaining);
            if (ready == 0) {
                free(accum);
                return make_err(MARCH_RECV_TIMEOUT_MSG);
            }
            if (ready < 0) {
                free(accum);
                return make_err("recv failed");
            }
        } else {
            /* No deadline: still park rather than block the scheduler thread. */
            if (march_wait_readable(fd, 0) < 0) { free(accum); return make_err("recv failed"); }
        }
        size_t to_read = sizeof(chunk);
        if ((int64_t)(total + to_read) > max_bytes)
            to_read = (size_t)(max_bytes - (int64_t)total);
        /* MSG_DONTWAIT: the readiness was a hint and may be stale; never let
         * the syscall itself hold the scheduler thread. */
        ssize_t n = recv(fd, chunk, to_read, MSG_DONTWAIT);
        /* march_errno_now(), not a direct `errno`: the wait above parked, so
         * on glibc the errno address clang computed before the park belongs
         * to the scheduler thread this green thread left (march_scheduler.h).
         * A real error read back as EAGAIN/EINTR is a busy retry loop; a
         * stale EAGAIN read as a real error is a spurious "recv failed". */
        int recv_errno = n < 0 ? march_errno_now() : 0;
        if (n < 0) {
            if (recv_errno == EINTR) continue;   /* preemption signal — retry */
            if (recv_errno == EAGAIN || recv_errno == EWOULDBLOCK) continue;  /* stale hint: wait again */
            free(accum);
            return make_err("recv failed");
        }
        if (n == 0) break;  /* connection closed */
        char *tmp = realloc(accum, total + (size_t)n);
        if (!tmp) { free(accum); return make_err("OOM"); }
        accum = tmp;
        memcpy(accum + total, chunk, (size_t)n);
        total += (size_t)n;
    }
    void *s = march_string_lit(accum ? accum : "", (int64_t)total);
    free(accum);
    return make_ok(s);
}

/* tcp_recv_chunk(fd, max_bytes) → Result(String, String)
 * Reads one chunk (up to max_bytes) from the socket. */
void *march_tcp_recv_chunk(int64_t fd_arg, int64_t max_bytes) {
    int fd = (int)fd_arg;
    size_t sz = max_bytes < 65536 ? (size_t)max_bytes : 65536;
    char *buf = malloc(sz);
    if (!buf) return make_err("OOM");
    /* Park until readable rather than block the scheduler thread in recv().
     * An fd carrying SO_RCVTIMEO (tcp_set_recv_timeout) keeps that deadline:
     * it is read back and applied to the wait, so the untimed recv still
     * times out exactly as it did when the kernel enforced it.  The
     * getsockopt is skipped for an fd never given one (fd_rcvtimeo_deadline). */
    int64_t deadline = fd_rcvtimeo_deadline(fd);
    ssize_t n;
    /* Read first and wait only when there is nothing yet: a reply already
     * buffered costs one recv, and one that is not (a database reply right
     * after its query) costs a recv that says EAGAIN and a wait that skips
     * its own readiness probe -- where waiting first paid a zero-timeout
     * poll() on every read, a third of a /db request's scheduler time on
     * macOS. */
    if (march_sched_fdwait_cancelled(fd)) {
        march_errno_set(ECANCELED);
        free(buf);
        return make_err("recv failed");
    }
    for (int first = 1;; first = 0) {
        if (!first) {
            int ready = march_sched_wait_fd_unready(fd, 0, deadline);
            if (ready == MARCH_FDWAIT_TIMEOUT) { free(buf); return make_err(MARCH_RECV_TIMEOUT_MSG); }
            if (ready < 0) { free(buf); return make_err("recv failed"); }
        }
        /* The readiness was a hint and may be stale: MSG_DONTWAIT so the
         * syscall never holds the scheduler thread, and back to the wait on
         * EAGAIN.  No preempt mask: a MSG_DONTWAIT recv cannot block, so
         * there is no SO_RCVTIMEO timer for SA_RESTART to reset (the
         * deadline lives in the wait above); march_preempt.h, "Exempt". */
        /* march_errno_now(), not a direct `errno`: the wait above parked, so
         * on glibc the errno address clang computed before the park belongs
         * to the scheduler thread this green thread left (march_scheduler.h).
         * A real error read back as EAGAIN/EINTR is a busy retry loop; a
         * stale EAGAIN read as a real error is a spurious "recv failed". */
        int recv_errno;
        do { n = recv(fd, buf, sz, MSG_DONTWAIT);
             recv_errno = n < 0 ? march_errno_now() : 0;
        } while (n < 0 && recv_errno == EINTR);
        if (n >= 0) break;
        if (recv_errno == EAGAIN || recv_errno == EWOULDBLOCK) continue;
        free(buf);
        return make_err("recv failed");
    }
    void *s = march_string_lit(buf, (int64_t)n);
    free(buf);
    return make_ok(s);
}

/* tcp_recv_chunk_timeout(fd, max_bytes, timeout_ms) → Result(String, String)
 * Reads one chunk (up to max_bytes), waiting at most timeout_ms for the peer
 * to send anything.  Returns Err(MARCH_RECV_TIMEOUT_MSG) — which the March
 * wrapper turns into Socket.RecvTimeout — when the deadline expires with the
 * socket still silent.
 *
 * A poll()-then-recv() pair rather than SO_RCVTIMEO: the deadline applies to
 * this call only and leaves no lasting property on the fd, so a caller mixing
 * timed and untimed reads on one connection gets exactly what it asked for.
 * timeout_ms <= 0 means "no timeout" and is equivalent to tcp_recv_chunk. */
void *march_tcp_recv_chunk_timeout(int64_t fd_arg, int64_t max_bytes, int64_t timeout_ms) {
    int fd = (int)fd_arg;
    size_t sz = max_bytes < 65536 ? (size_t)max_bytes : 65536;
    char *buf = malloc(sz);
    if (!buf) return make_err("OOM");
    int64_t deadline = timeout_ms > 0 ? march_now_ms() + timeout_ms : 0;
    ssize_t n;
    /* Read first, wait on EAGAIN: see march_tcp_recv_chunk. */
    if (march_sched_fdwait_cancelled(fd)) {
        march_errno_set(ECANCELED);
        free(buf);
        return make_err("recv failed");
    }
    for (int first = 1;; first = 0) {
        if (!first) {
            /* Unmasked: the wait parks this green thread (see march_sched_wait_fd). */
            int ready = march_sched_wait_fd_unready(fd, 0, deadline);
            if (ready == MARCH_FDWAIT_TIMEOUT) { free(buf); return make_err(MARCH_RECV_TIMEOUT_MSG); }
            if (ready < 0) { free(buf); return make_err("recv failed"); }
        }
        /* Readiness is a hint that may be stale: MSG_DONTWAIT, back to the
         * wait on EAGAIN, deadline still counting.  Unmasked: it cannot
         * block (march_preempt.h, "Exempt"). */
        /* march_errno_now(), not a direct `errno`: the wait above parked, so
         * on glibc the errno address clang computed before the park belongs
         * to the scheduler thread this green thread left (march_scheduler.h).
         * A real error read back as EAGAIN/EINTR is a busy retry loop; a
         * stale EAGAIN read as a real error is a spurious "recv failed". */
        int recv_errno;
        do { n = recv(fd, buf, sz, MSG_DONTWAIT);
             recv_errno = n < 0 ? march_errno_now() : 0;
        } while (n < 0 && recv_errno == EINTR);
        if (n >= 0) break;
        if (recv_errno == EAGAIN || recv_errno == EWOULDBLOCK) continue;
        free(buf);
        return make_err("recv failed");
    }

    void *s = march_string_lit(buf, (int64_t)n);
    free(buf);
    return make_ok(s);
}

/* tcp_recv_timeout(fd, max_bytes, timeout_ms) → Result(Option(String), String)
 *
 * The same read as march_tcp_recv_chunk_timeout above — same unmasked recv,
 * same errno capture, same march_wait_readable — and differs only in how it
 * reports an expired deadline: Ok(None) rather than Err(MARCH_RECV_TIMEOUT_MSG).
 *
 * A timeout is the ABSENCE of an event, not an error about the connection, so
 * a caller that wants to branch on it does not have to match a sentinel string
 * that a future rewording would silently break.  Ok(Some("")) is still a clean
 * EOF, as tcp_recv_chunk has always reported it.
 *
 * Option(String) is a nullable pointer at the C ABI, so Ok(None) is
 * make_ok(NULL) — see march_file_read_line.
 */
void *march_tcp_recv_timeout(int64_t fd_arg, int64_t max_bytes, int64_t timeout_ms) {
    int fd = (int)fd_arg;
    size_t sz = max_bytes < 65536 ? (size_t)max_bytes : 65536;
    char *buf = malloc(sz);
    if (!buf) return make_err("OOM");
    int64_t deadline = timeout_ms > 0 ? march_now_ms() + timeout_ms : 0;
    ssize_t n;
    int recv_errno = 0;
    for (;;) {
        /* Unmasked: the wait parks this green thread (see march_sched_wait_fd). */
        int ready = march_sched_wait_fd(fd, 0, deadline);
        if (ready == MARCH_FDWAIT_TIMEOUT) { free(buf); return make_ok(NULL); }
        if (ready < 0) { free(buf); return make_err("recv failed"); }
        /* MSG_DONTWAIT: no preempt mask needed (march_preempt.h, "Exempt"). */
        /* march_errno_now(), not a direct `errno`: the wait above parked, so
         * on glibc the errno address clang computed before the park belongs
         * to the scheduler thread this green thread left (march_scheduler.h).
         * A real error read back as EAGAIN/EINTR is a busy retry loop; a
         * stale EAGAIN read as a real error is a spurious "recv failed". */
        do { n = recv(fd, buf, sz, MSG_DONTWAIT);
             recv_errno = n < 0 ? march_errno_now() : 0;
        } while (n < 0 && recv_errno == EINTR);
        if (n >= 0) break;
        if (recv_errno == EAGAIN || recv_errno == EWOULDBLOCK) continue;   /* stale hint */
        break;
    }
    if (n < 0) {
        int timed_out = 0;
        free(buf);
        if (timed_out) return make_ok(NULL);
        return make_err("recv failed");
    }
    void *s = march_string_lit(buf, (int64_t)n);
    free(buf);
    return make_ok(s);
}

/* tcp_set_recv_timeout(fd, timeout_ms) → Result(Unit, String)
 * Sets SO_RCVTIMEO on fd: every subsequent blocking read on this descriptor
 * fails rather than hanging once timeout_ms elapses with no data.
 *
 * Unlike tcp_recv_chunk_timeout this is a PERSISTENT property of the fd, and
 * that is the whole point — it is the only mechanism that reaches reads made
 * through OpenSSL, so a TLS client sets it on the fd before Tls.connect to
 * bound both the handshake and every later SSL_read.  The cost of that reach
 * is that a deadline firing part-way through a TLS record leaves the session
 * unusable: the contract is close the connection, not retry the read.
 *
 * timeout_ms <= 0 clears the deadline (POSIX: a zero timeval blocks forever). */
void *march_tcp_set_recv_timeout(int64_t fd_arg, int64_t timeout_ms) {
    int fd = (int)fd_arg;
    struct timeval tv;
    if (timeout_ms <= 0) {
        tv.tv_sec = 0;
        tv.tv_usec = 0;
    } else {
        tv.tv_sec = (time_t)(timeout_ms / 1000);
        tv.tv_usec = (suseconds_t)((timeout_ms % 1000) * 1000);
    }
    /* The memo bit goes up BEFORE the option and comes down only AFTER it is
     * cleared, so a concurrent reader that skips the getsockopt never misses a
     * timeout that is in force (see fd_rcvtimeo_deadline). */
    if (timeout_ms > 0) fd_flags_set(fd, FDF_RCVTIMEO);
    if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv)) != 0) {
        char errbuf[64];
        snprintf(errbuf, sizeof(errbuf), "setsockopt(SO_RCVTIMEO): %s", strerror(errno));
        return make_err(errbuf);
    }
    if (timeout_ms <= 0) fd_flags_clear(fd, FDF_RCVTIMEO);
    return make_ok(make_unit());
}

/* tcp_recv_exact(fd, n) → Result(Bytes, String)
 * Reads exactly n bytes from the socket, blocking until all are received.
 * A socket with a receive timeout (tcp_set_recv_timeout / SO_RCVTIMEO) bounds
 * the whole read by it, as tcp_recv does: the parked wait never sees the
 * kernel's timer, so the timeout is read back here and turned into a
 * scheduler deadline. Err("tcp_recv_exact: timed out") once it passes. */
void *march_tcp_recv_exact(int64_t fd, int64_t n) {
    if (n <= 0) {
        /* Ok(Bytes("")) — an empty Bytes wrapper, not a bare empty String. */
        return make_ok(make_bytes_from_raw(NULL, 0));
    }
    /* No getsockopt for an fd never given a timeout (fd_rcvtimeo_deadline). */
    int64_t deadline = fd_rcvtimeo_deadline((int)fd);
    uint8_t *buf = (uint8_t *)malloc((size_t)n);
    if (!buf) return make_err("tcp_recv_exact: OOM");
    size_t received = 0;
    /* Read FIRST, park only when the socket has nothing (EAGAIN).  Depot
     * reads each Postgres message as recv_exact(5) then recv_exact(len), and
     * a reply's messages arrive together, so all but the first read of a
     * reply find their bytes already buffered: waiting up front cost a
     * zero-timeout poll() per call (march_sched_wait_fd's fast path) for
     * nothing.  Neither the recv nor the wait is masked: the wait parks, and
     * a MSG_DONTWAIT recv cannot block (march_preempt.h, "Exempt").  The
     * deadline is still enforced by the wait; a read that keeps finding data
     * never needs it.  A socket another task closed is shut down
     * (march_handle_close), so the read sees EOF and fails as before. */
    int need_wait = 0;
    while ((int64_t)received < n) {
        if (need_wait) {
            int ready = march_sched_wait_fd((int)fd, 0, deadline);
            if (ready == MARCH_FDWAIT_TIMEOUT) {
                free(buf);
                return make_err("tcp_recv_exact: timed out");
            }
            if (ready < 0) {
                free(buf);
                return make_err("tcp_recv_exact: wait failed");
            }
            need_wait = 0;
        }
        ssize_t r = recv((int)fd, buf + received, (size_t)(n - (int64_t)received), MSG_DONTWAIT);
        /* march_errno_now(), not a direct `errno`: an earlier wait may have
         * parked, so on glibc the errno address clang computed before the
         * park belongs to the scheduler thread this green thread left
         * (march_scheduler.h).  A real error read back as EAGAIN/EINTR is a
         * busy retry loop; a stale EAGAIN read as a real error is a spurious
         * "recv failed". */
        int recv_errno = r < 0 ? march_errno_now() : 0;
        if (r < 0 && recv_errno == EINTR) continue;   /* preemption signal — retry */
        if (r < 0 && (recv_errno == EAGAIN || recv_errno == EWOULDBLOCK)) {
            need_wait = 1;                             /* nothing buffered: park */
            continue;
        }
        if (r <= 0) {
            free(buf);
            return make_err("tcp_recv_exact: connection closed");
        }
        received += (size_t)r;
    }
    /* The March-side declaration is `tcp_recv_exact : Int -> Int -> Result(Bytes, String)`,
     * where `type Bytes = Bytes(String)`.  Return the Bytes WRAPPER, not a bare
     * march_string: `match Ok(header) -> Bytes.get(header, 0)` destructures the
     * constructor first and reads the payload at offset 16. */
    void *b = make_bytes_from_raw(buf, n);
    free(buf);
    return make_ok(b);
}

/* ── Reading a streamed response ─────────────────────────────────────────
 * tcp_recv_http_headers, tcp_recv_chunked_frame and tcp_recv_chunk read one
 * response in turn from the same descriptor and keep nothing between calls,
 * so each consumes exactly its own bytes: lines are read a byte at a time.
 * lib/eval/http_response_read.ml is the interpreter's twin; the two return the
 * same results and word every error the same. */
#define MARCH_HTTP_MAX_HEAD  65536
#define MARCH_HTTP_MAX_LINE  8192
#define MARCH_HTTP_MAX_FRAME (64 * 1024 * 1024)

/* One recv of up to [n] bytes that parks the green thread instead of holding
 * the scheduler thread (see march_tcp_recv_chunk).  Bytes read, 0 at EOF, -1
 * on an error, -2 when the descriptor's receive timeout passed. */
static ssize_t recv_parked(int fd, void *buf, size_t n, int64_t deadline) {
    for (int first = 1;; first = 0) {
        if (!first) {
            int ready = march_sched_wait_fd_unready(fd, 0, deadline);
            if (ready == MARCH_FDWAIT_TIMEOUT) return -2;
            if (ready < 0) return -1;
        }
        ssize_t r = recv(fd, buf, n, MSG_DONTWAIT);
        if (r >= 0) return r;
        /* Not a direct `errno`: the wait may have moved this green thread to
         * another scheduler thread (march_scheduler.h). */
        int e = march_errno_now();
        if (e != EINTR && e != EAGAIN && e != EWOULDBLOCK) return -1;
    }
}

static const char *recv_parked_error(ssize_t r, const char *at_eof) {
    return r == 0 ? at_eof : r == -2 ? MARCH_RECV_TIMEOUT_MSG : "recv failed";
}

/* Read one line into [buf] without its LF or CRLF: its length, 0 or more, or
 * -1 with *err set. */
static ssize_t recv_line(int fd, char *buf, size_t cap, int64_t deadline,
                         const char *at_eof, const char **err) {
    size_t n = 0;
    for (;;) {
        char c;
        ssize_t r = recv_parked(fd, &c, 1, deadline);
        if (r <= 0) { *err = recv_parked_error(r, at_eof); return -1; }
        if (c == '\n') return (ssize_t)(n > 0 && buf[n - 1] == '\r' ? n - 1 : n);
        if (n == cap) { *err = "http response: line too long"; return -1; }
        buf[n++] = c;
    }
}

static int is_ows(char c) { return c == ' ' || c == '\t'; }

static int http_field_name_is(const char *b, const char *colon, const char *name) {
    size_t n = strlen(name);
    return (size_t)(colon - b) == n && istrncmp(b, name, n) == 0;
}

/* tcp_recv_chunked_frame(fd) → Result(String, String)
 * Reads one chunk of a chunked body (RFC 9112 section 7.1) and returns its
 * data; Ok("") after the last chunk and its trailer fields. */
void *march_tcp_recv_chunked_frame(int64_t fd_arg) {
    int fd = (int)fd_arg;
    if (march_sched_fdwait_cancelled(fd)) return make_err("recv failed");
    int64_t deadline = fd_rcvtimeo_deadline(fd);
    const char *err = NULL;
    char line[MARCH_HTTP_MAX_LINE];
    ssize_t len = recv_line(fd, line, sizeof line, deadline,
                            "http response: connection closed inside the body", &err);
    if (len < 0) return make_err(err);
    size_t size = 0;
    ssize_t i = 0;
    for (; i < len; i++) {
        char c = line[i];
        int d = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10
              : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
        if (d < 0) break;
        size = size * 16 + (size_t)d;
        if (size > MARCH_HTTP_MAX_FRAME) return make_err("http response: chunk larger than 64 MiB");
    }
    /* Digits, then the end or an extension. */
    if (i == 0 || (i < len && line[i] != ';' && !is_ows(line[i])))
        return make_err("http response: invalid chunk size");
    if (size == 0) {
        /* Trailer fields up to an empty line.  A server that closes right after
         * the last chunk has still sent the whole body. */
        for (size_t total = 0;;) {
            len = recv_line(fd, line, sizeof line, deadline, "", &err);
            if (len < 0 && *err) return make_err(err);
            if (len <= 0) return make_ok(march_string_lit("", 0));
            total += (size_t)len;
            if (total > MARCH_HTTP_MAX_HEAD) return make_err("http response: trailers too long");
        }
    }
    /* Straight into the String that is returned: no second copy. */
    march_string *s = march_string_alloc((int64_t)size);
    size_t got = 0;
    while (got < size) {
        ssize_t r = recv_parked(fd, s->data + got, size - got, deadline);
        if (r <= 0) {
            march_decrc(s);
            return make_err(recv_parked_error(r, "http response: connection closed inside the body"));
        }
        got += (size_t)r;
    }
    len = recv_line(fd, line, 2, deadline, "http response: connection closed inside the body", &err);
    if (len != 0) {
        march_decrc(s);
        return make_err(len > 0 || strcmp(err, "http response: line too long") == 0
                        ? "http response: chunk longer than its size" : err);
    }
    return make_ok(s);
}

/* tcp_recv_http_headers(fd) → Result((String, Int, Bool), String)
 * Reads a response head up to and including its empty line, and no further:
 * (the head, its Content-Length or -1, whether the body is chunked). */
void *march_tcp_recv_http_headers(int64_t fd_arg) {
    int fd = (int)fd_arg;
    if (march_sched_fdwait_cancelled(fd)) return make_err("recv failed");
    int64_t deadline = fd_rcvtimeo_deadline(fd);
    size_t cap = 1024, total = 0;
    char *head = malloc(cap);
    if (!head) return make_err("OOM");
    while (total < 4 || memcmp(head + total - 4, "\r\n\r\n", 4) != 0) {
        if (total == MARCH_HTTP_MAX_HEAD) {
            free(head);
            return make_err("http response: headers longer than 65536 bytes");
        }
        if (total == cap) {
            char *grown = realloc(head, cap *= 2);
            if (!grown) { free(head); return make_err("OOM"); }
            head = grown;
        }
        ssize_t r = recv_parked(fd, head + total, 1, deadline);
        if (r <= 0) {
            free(head);
            return make_err(recv_parked_error(r, "http response: connection closed before the end of the headers"));
        }
        total++;
    }

    int64_t content_length = -1;
    int chunked = 0, bad_length = 0;
    const char *end = head + total;
    const char *line = memchr(head, '\n', total);      /* the status line's end */
    for (line++; line < end; ) {
        const char *le = memchr(line, '\n', (size_t)(end - line));
        const char *b = line, *e = le;
        line = le + 1;
        const char *colon = memchr(b, ':', (size_t)(e - b));
        if (!colon) continue;
        const char *v = colon + 1;
        if (e > v && e[-1] == '\r') e--;
        while (v < e && is_ows(*v)) v++;
        while (e > v && is_ows(e[-1])) e--;
        if (http_field_name_is(b, colon, "content-length")) {
            int64_t n = 0;
            const char *q = v;
            for (; q < e && *q >= '0' && *q <= '9' && n < INT64_MAX / 100; q++) n = n * 10 + (*q - '0');
            if (v == e || q < e || (content_length >= 0 && content_length != n)) bad_length = 1;
            content_length = n;
        } else if (http_field_name_is(b, colon, "transfer-encoding")) {
            /* `chunked` is always the last coding (RFC 9112 section 6.1). */
            const char *last = e;
            while (last > v && last[-1] != ',') last--;
            while (last < e && is_ows(*last)) last++;
            chunked = e - last == 7 && istrncmp(last, "chunked", 7) == 0;
        }
    }
    void *head_str = march_string_lit(head, (int64_t)total);
    free(head);
    /* Transfer-Encoding overrides Content-Length (RFC 9112 section 6.3). */
    if (bad_length && !chunked) {
        march_decrc(head_str);
        return make_err("http response: invalid Content-Length");
    }
    void *t = march_alloc(16 + 3 * 8);   /* tuple, tag 0; its scalars are tagged */
    *(void **)((char *)t + 16)   = head_str;
    *(int64_t *)((char *)t + 24) = content_length * 2 + 1;
    *(int64_t *)((char *)t + 32) = (chunked ? 1 : 0) * 2 + 1;
    return make_ok(t);
}

/* Connect to host:port as a TCP client.
 * Returns Ok(fd:i64) on success, Err(reason:string) on failure.
 * Tag convention: Ok=tag0, Err=tag1 (matches march_runtime.c mk_ok/mk_err). */
static void *tcp_connect_impl(void *host_ptr, int64_t port, int64_t timeout_ms);

void *march_tcp_connect(void *host_ptr, int64_t port) {
    return tcp_connect_impl(host_ptr, port, 0);
}

/* tcp_connect_timeout(host, port, timeout_ms) -> Result(Int, String)
 * As tcp_connect, but the TCP handshake is bounded: a peer behind a
 * partition that drops SYNs (no RST, no answer) fails with
 * "tcp_connect: Operation timed out" after timeout_ms instead of waiting out
 * the kernel's SYN retries (~75 s macOS, ~127 s Linux).  timeout_ms <= 0 means
 * no bound.  The cluster node service's redial loop needs this
 * (specs/todos/2026-09-18-cluster-node-service.md).  The name lookup is not
 * covered: getaddrinfo has no deadline. */
void *march_tcp_connect_timeout(void *host_ptr, int64_t port, int64_t timeout_ms) {
    return tcp_connect_impl(host_ptr, port, timeout_ms);
}

static void *tcp_connect_impl(void *host_ptr, int64_t port, int64_t timeout_ms) {
    if (!host_ptr) {
        void *s = march_string_lit("tcp_connect: null host", 22);
        void *r = march_alloc(24);
        ((march_hdr *)r)->tag = 1; /* Err */
        *(void **)((char *)r + 16) = s;
        return r;
    }
    march_string *hs = (march_string *)host_ptr;
    char *host = hs->data;
    char port_str[16];
    snprintf(port_str, sizeof(port_str), "%d", (int)port);

    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family   = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    /* The lookup runs on a helper thread and parks this green thread
     * (march_sched_getaddrinfo): a slow resolver no longer holds the
     * scheduler thread, and the preemption signal never reaches the call
     * (it is not async-signal-safe on macOS -- the helper is not a scheduler
     * thread, so it is never signalled).  Unmasked, as every park must be. */
    if (march_sched_getaddrinfo(host, port_str, &hints, &res) != 0 || !res) {
        void *s = march_string_lit("tcp_connect: getaddrinfo failed", 31);
        void *r = march_alloc(24);
        ((march_hdr *)r)->tag = 1; /* Err */
        *(void **)((char *)r + 16) = s;
        return r;
    }
    /* Mask preemption (SIGUSR1) across socket()/connect(): see
     * march_block_preempt(). */
    sigset_t saved;
    march_block_preempt(&saved);
    int fd = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    if (fd < 0) {
        march_unblock_preempt(&saved);
        freeaddrinfo(res);
        void *s = march_string_lit("tcp_connect: socket failed", 26);
        void *r = march_alloc(24);
        ((march_hdr *)r)->tag = 1; /* Err */
        *(void **)((char *)r + 16) = s;
        return r;
    }
    /* Non-blocking for the connect itself, so the handshake with a remote
     * host parks this green thread (march_sched_wait_fd, below) instead of
     * holding its scheduler thread; the flags are restored before the fd is
     * handed out, every reader and writer assumes a blocking socket.
     * (getaddrinfo above still blocks: there is no async resolver.) */
    /* A fresh descriptor: drop the number's previous memo entries, set
     * SO_NOSIGPIPE once (fd_flags_created). */
    fd_flags_created(fd, 0);
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    /* connect() is the one blocking call here that must NOT simply be
     * re-issued on EINTR.  Unlike recv()/send(), an interrupted connect()
     * leaves the handshake running in the KERNEL: POSIX says the connection
     * is established asynchronously, and a second connect() on the same fd
     * then reports the state of that in-flight attempt — EALREADY while it
     * is still going, EISCONN once it has landed — rather than starting a
     * new one.  The old `do { connect } while (errno == EINTR)` loop
     * therefore turned a connection that had actually SUCCEEDED into a hard
     * failure: "tcp_connect: Socket is already connected".
     *
     * That made it a concurrency bug even though this function holds no
     * shared state.  march_block_preempt() below masks SIGUSR1, but the mask
     * is per-OS-thread while green threads multiplex over those threads, so
     * it does not reliably hold — and preemption fires every
     * MARCH_QUANTUM_US (1ms) per scheduler thread.  A process running one
     * green thread almost never takes a signal inside connect(); a process
     * running several concurrent outbound requests takes them constantly.
     * Symptom: a single HTTPS client worked, four concurrent ones failed
     * immediately, each reporting EISCONN.
     *
     * The correct recovery from EINTR (and from EINPROGRESS, should the fd
     * ever arrive non-blocking) is to wait for the socket to become
     * writable and read the true outcome out of SO_ERROR.
     *
     * The outcome travels in `cerr`, never through errno: the wait below
     * parks, the green thread can resume on another scheduler thread, and on
     * glibc a direct `errno` after that is the OLD thread's (see
     * march_errno_now).  Writing SO_ERROR's ECONNREFUSED into errno and
     * reading it back reported "Interrupted system call" or "Success"
     * instead, and the cluster node service, which classifies a dial as
     * refused by that text, never saw the refusal
     * (test/native/tcp_connect_refused_after_park.march). */
    int crc = connect(fd, res->ai_addr, res->ai_addrlen);
    int cerr = crc < 0 ? errno : 0;
    if (crc < 0 && (cerr == EINTR || cerr == EINPROGRESS)) {
        /* The wait parks the green thread: it must run UNMASKED (see
         * march_sched_wait_fd's contract), and the readiness it reports is a
         * hint, so the outcome is read from SO_ERROR after a zero-timeout
         * poll confirms writability. */
        march_unblock_preempt(&saved);
        int so_err = 0;
        int64_t deadline = timeout_ms > 0 ? march_now_ms() + timeout_ms : 0;
        for (;;) {
            int w = march_sched_wait_fd(fd, 1, deadline);
            if (w == MARCH_FDWAIT_TIMEOUT) { so_err = ETIMEDOUT; break; }
            if (w < 0) { so_err = march_errno_now(); if (!so_err) so_err = EIO; break; }
            struct pollfd pfd = { fd, POLLOUT, 0 };
            int prc;
            do { prc = poll(&pfd, 1, 0); } while (prc < 0 && march_errno_now() == EINTR);
            if (prc < 0) { so_err = march_errno_now(); break; }
            if (prc == 0) continue;                       /* stale hint */
            socklen_t so_len = sizeof(so_err);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &so_len) != 0) so_err = march_errno_now();
            break;
        }
        march_block_preempt(&saved);
        cerr = so_err;
        crc = so_err == 0 ? 0 : -1;
    } else if (crc < 0 && cerr == EISCONN) {
        /* Belt and braces: an EISCONN here means the handshake we asked for
         * completed, which is success, not failure. */
        crc = 0;
        cerr = 0;
    }
    /* Back to blocking: readers and writers of this fd assume it. */
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl);
    /* Disable Nagle, as connection_thread does for accepted sockets.  Clients
     * write a request as several small writes and then wait for the reply
     * (a Postgres extended query is Parse/Bind/Describe/Execute/Sync, five
     * writes).  With Nagle on, every write after the first is held until the
     * peer ACKs, and Linux delays that ACK ~40 ms, so each round trip stalled
     * ~40 ms on Linux (measured: 42.7 ms per query against Postgres 18; 0.07
     * ms with TCP_NODELAY).  macOS loopback ACKs at once and never showed it.
     * Best-effort: a socket that refuses the option still works. */
#if defined(IPPROTO_TCP) && defined(TCP_NODELAY)
    if (crc == 0) {
        int one = 1;
        (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    }
#endif
    if (crc < 0) {
        int saved_errno = cerr;
        march_unblock_preempt(&saved);
        close(fd);
        freeaddrinfo(res);
        /* Surface the real errno instead of a hardcoded guess — "connection
         * refused" here previously meant any connect() failure, which hid
         * the actual cause (e.g. EHOSTUNREACH/EPERM from macOS's Local
         * Network TCC permission, vs a genuine ECONNREFUSED). */
        char msg[96];
        int msg_len = snprintf(msg, sizeof(msg), "tcp_connect: %s",
                                strerror(saved_errno));
        void *s = march_string_lit(msg, msg_len);
        void *r = march_alloc(24);
        ((march_hdr *)r)->tag = 1; /* Err */
        *(void **)((char *)r + 16) = s;
        return r;
    }
    march_unblock_preempt(&saved);
    freeaddrinfo(res);
    /* Return Ok(fd) — fd stored as i64 field 0, Ok=tag0.
     * Pre-tag the Int payload with (n<<1)|1 per the uniform low-bit
     * integer tagging scheme (same pattern as march_string_to_int in
     * march_runtime.c): the compiler emits `ashr #1` when extracting
     * the Int from Ok(_), so a raw value would be halved on untag. */
    void *ok_obj = march_alloc(24);
    /* tag stays 0 = Ok */
    *(int64_t *)((char *)ok_obj + 16) = ((int64_t)fd << 1) | 1;
    return ok_obj;
}

static void *unix_connect_err(const char *why) {
    char msg[128];
    int n = snprintf(msg, sizeof(msg), "unix_connect: %s", why);
    void *r = march_alloc(24);
    ((march_hdr *)r)->tag = 1; /* Err */
    *(void **)((char *)r + 16) = march_string_lit(msg, n);
    return r;
}

/* unix_connect(path) -> Result(Int, String): a stream socket connected to the
 * one that listens at `path` on this machine.  The kernel answers at once, so
 * nothing here parks: a listener whose queue is full is an error (Linux:
 * EAGAIN on a non-blocking socket), not a wait that would hold the scheduler
 * thread.  A path with a NUL byte, or one longer than sun_path, is refused
 * rather than cut: what is left of it could name another socket. */
void *march_unix_connect(void *path_ptr) {
    struct sockaddr_un a;
    march_string *ps = (march_string *)path_ptr;
    if (!ps || ps->len == 0) return unix_connect_err("empty path");
    if (memchr(ps->data, 0, (size_t)ps->len)) return unix_connect_err("the path has a NUL byte");
    if ((size_t)ps->len >= sizeof(a.sun_path)) return unix_connect_err("the path is too long for a socket");
    memset(&a, 0, sizeof(a));
    a.sun_family = AF_UNIX;
    memcpy(a.sun_path, ps->data, (size_t)ps->len);
    /* Preemption masked across socket()/connect(), as in tcp_connect_impl. */
    sigset_t saved;
    march_block_preempt(&saved);
    int err = 0;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        err = errno;
    } else {
        fd_flags_created(fd, 0);
        int fl = fcntl(fd, F_GETFL, 0);
        if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
        int rc;
        do { rc = connect(fd, (struct sockaddr *)&a, sizeof(a)); } while (rc < 0 && errno == EINTR);
        if (rc < 0 && errno != EISCONN) err = errno;
        /* Back to blocking: readers and writers of this fd assume it. */
        if (fl >= 0) (void)fcntl(fd, F_SETFL, fl);
        if (err) close(fd);
    }
    march_unblock_preempt(&saved);
    if (err) return unix_connect_err(strerror(err));
    void *ok_obj = march_alloc(24);   /* tag stays 0 = Ok */
    *(int64_t *)((char *)ok_obj + 16) = ((int64_t)fd << 1) | 1;
    return ok_obj;
}

/* The body of a request from march_http_parse_pipelined as a March String:
 * a Content-Length body copied, a chunked body decoded. */
static void *march_http_body_string(const march_http_request_t *req) {
    if (!req->body_chunked)
        return march_string_lit(req->body, (int64_t)req->body_len);
    march_string *s = (march_string *)march_string_alloc((int64_t)req->body_len);
    march_http_body_copy(req, s->data);
    s->data[req->body_len] = '\0';
    return s;
}

/* ── HTTP builtins ─────────────────────────────────────────────────────── */

/* Parse raw HTTP request string.
 * Returns: Ok(tuple(method_str, path_str, headers_list, body_str))
 *       or Err(reason_str)
 *
 * Result tag layout:  Ok=0, Err=1  (matches march_runtime.c mk_ok/mk_err)
 *
 * When MARCH_HTTP_USE_SIMD is defined (default), delegates to the SIMD-
 * accelerated parser in march_http_parse_simd.c, then converts the raw C
 * string slices into March heap objects.  Define MARCH_HTTP_DISABLE_SIMD
 * to use the legacy scalar path instead.
 */
void *march_http_parse_request(void *raw_string) {
    if (!raw_string) return make_err("null input");
    march_string *raw = (march_string *)raw_string;
    const char *data     = raw->data;
    size_t      data_len = (size_t)raw->len;

#if defined(MARCH_HTTP_USE_SIMD)
    /* ── SIMD fast path ─────────────────────────────────────────────── */
    march_http_request_t parsed;
    int result = march_http_parse_request_simd(data, data_len, &parsed);
    if (result < 0) return make_err("malformed request");
    if (result == 0) return make_err("incomplete request");

    /* Convert method and path to March strings */
    void *method_str = march_string_lit(parsed.method,
                                        (int64_t)parsed.method_len);
    void *path_str   = march_string_lit(parsed.path,
                                        (int64_t)parsed.path_len);

    /* Build header list (prepend each header → reverse order,
     * matching the legacy scalar path behaviour) */
    void *headers = make_nil();
    for (size_t i = 0; i < parsed.num_headers; i++) {
        const march_http_header_t *h = &parsed.headers[i];
        void *hname = march_string_lit(h->name,  (int64_t)h->name_len);
        void *hval  = march_string_lit(h->value, (int64_t)h->value_len);
        void *hdr   = make_header(hname, hval);
        headers     = make_cons(hdr, headers);
    }

    /* Body is everything after the header section; a chunked body is
     * decoded, and must be complete and well-formed. */
    void *body_str;
    if (parsed.body_chunked) {
        march_http_request_t whole;
        size_t consumed = 0;
        int n = march_http_parse_pipelined(data, data_len, &whole, 1, &consumed);
        if (n < 0) return make_err("malformed request");
        if (n == 0) return make_err("incomplete request");
        body_str = march_http_body_string(&whole);
    } else {
        const char *body_start = data + parsed.header_end;
        size_t       body_len  = data_len > parsed.header_end
                                 ? data_len - parsed.header_end : 0;
        body_str = march_string_lit(body_start, (int64_t)body_len);
    }

    void *tup = make_tuple4(method_str, path_str, headers, body_str);
    return make_ok(tup);

#else /* MARCH_HTTP_DISABLE_SIMD — legacy scalar path */

    /* Find \r\n\r\n */
    size_t hdr_end = 0;
    int found = 0;
    for (size_t i = 0; i + 3 < data_len; i++) {
        if (data[i] == '\r' && data[i+1] == '\n' &&
            data[i+2] == '\r' && data[i+3] == '\n') {
            hdr_end = i;
            found = 1;
            break;
        }
    }
    if (!found) hdr_end = data_len;

    /* Parse request line */
    const char *p = data;
    const char *eol = NULL;
    for (size_t i = 0; i < hdr_end; i++) {
        if (data[i] == '\r' && data[i+1] == '\n') {
            eol = data + i;
            break;
        }
    }
    if (!eol) return make_err("malformed request line");

    const char *sp1 = memchr(p, ' ', (size_t)(eol - p));
    if (!sp1) return make_err("missing method");
    void *method_str = march_string_lit(p, (int64_t)(sp1 - p));

    const char *path_start = sp1 + 1;
    const char *sp2 = memchr(path_start, ' ', (size_t)(eol - path_start));
    if (!sp2) sp2 = eol;
    void *path_str = march_string_lit(path_start, (int64_t)(sp2 - path_start));

    void *headers = make_nil();
    const char *line = eol + 2;
    const char *headers_end = found ? (data + hdr_end) : (data + data_len);
    while (line < headers_end) {
        const char *line_end = line;
        while (line_end < headers_end - 1 &&
               !(line_end[0] == '\r' && line_end[1] == '\n'))
            line_end++;
        if (line_end == line) break;

        const char *colon = memchr(line, ':', (size_t)(line_end - line));
        if (colon) {
            void *hname = march_string_lit(line, (int64_t)(colon - line));
            const char *val_start = colon + 1;
            while (val_start < line_end && *val_start == ' ') val_start++;
            const char *val_end = line_end;
            while (val_end > val_start &&
                   (val_end[-1] == ' ' || val_end[-1] == '\r'))
                val_end--;
            void *hval = march_string_lit(val_start, (int64_t)(val_end - val_start));
            void *hdr  = make_header(hname, hval);
            headers = make_cons(hdr, headers);
        }
        line = line_end + 2;
    }

    const char *body_start = found ? (data + hdr_end + 4) : (data + data_len);
    size_t body_len = (size_t)(data + data_len - body_start);
    if (body_start > data + data_len) body_len = 0;
    void *body_str = march_string_lit(body_start, (int64_t)body_len);

    void *tup = make_tuple4(method_str, path_str, headers, body_str);
    return make_ok(tup);
#endif /* MARCH_HTTP_USE_SIMD */
}

/* Serialize an HTTP/1.1 response.
 * headers: March List(Header) — tag=0 Nil, tag=1 Cons(Header, rest)
 *   Header = Header(name_str, value_str), single constructor (tag=0),
 *            fields at offsets 16 (name) and 24 (value).
 */
static void *serialize_response(int64_t status, void *headers, void *body,
                                int early_hints) {
    /* Determine reason phrase */
    const char *reason;
    switch (status) {
        case 200: reason = "OK"; break;
        case 201: reason = "Created"; break;
        case 204: reason = "No Content"; break;
        case 301: reason = "Moved Permanently"; break;
        case 302: reason = "Found"; break;
        case 304: reason = "Not Modified"; break;
        case 400: reason = "Bad Request"; break;
        case 401: reason = "Unauthorized"; break;
        case 403: reason = "Forbidden"; break;
        case 404: reason = "Not Found"; break;
        case 405: reason = "Method Not Allowed"; break;
        case 500: reason = "Internal Server Error"; break;
        case 101: reason = "Switching Protocols"; break;
        case 103: reason = early_hints ? "Early Hints" : ""; break;
        default:  reason = ""; break;
    }

    march_string *body_s = (march_string *)body;
    int64_t body_len = body_s ? body_s->len : 0;

    /* Build response into a growable buffer */
    size_t cap = 4096;
    char *buf = malloc(cap);
    if (!buf) return march_string_lit("", 0);
    size_t len = 0;

#define APPEND_STR(s, n) do { \
    size_t _n = (n); \
    while (len + _n + 1 > cap) { cap *= 2; char *nb = realloc(buf, cap); if (!nb) { free(buf); return march_string_lit("", 0); } buf = nb; } \
    memcpy(buf + len, (s), _n); len += _n; \
} while (0)

#define APPEND_CSTR(s) APPEND_STR((s), strlen(s))

    /* Status line */
    char status_line[64];
    int sl_len = snprintf(status_line, sizeof(status_line),
                          "HTTP/1.1 %lld %s\r\n", (long long)status, reason);
    APPEND_STR(status_line, (size_t)sl_len);

    /* Headers from the March list */
    void *cur = headers;
    while (cur) {
        int32_t tag = *(int32_t *)((char *)cur + 8);
        if (tag == 0) break;  /* Nil */
        /* Cons: field0=head (Header), field1=tail */
        void *hdr  = *(void **)((char *)cur + 16);
        void *tail = *(void **)((char *)cur + 24);
        /* Header = Header(name, value), tag=0, fields at 16/24 */
        march_string *hname = *(march_string **)((char *)hdr + 16);
        march_string *hval  = *(march_string **)((char *)hdr + 24);
        /* Drop a header that would break its line (see
         * march_response_add_header). */
        if (!march_http_field_ok(hname->data, (size_t)hname->len,
                                 hval->data, (size_t)hval->len)
            || (early_hints &&
                ((hname->len == 14 && istrncmp(hname->data, "content-length", 14) == 0)
                 || (hname->len == 17 && istrncmp(hname->data, "transfer-encoding", 17) == 0)
                 || (hname->len == 10 && istrncmp(hname->data, "connection", 10) == 0)))) {
            cur = tail;
            continue;
        }
        APPEND_STR(hname->data, (size_t)hname->len);
        APPEND_CSTR(": ");
        APPEND_STR(hval->data, (size_t)hval->len);
        APPEND_CSTR("\r\n");
        cur = tail;
    }

    /* Content-Length */
    if (!early_hints) {
        char cl_line[48];
        int cl_len = snprintf(cl_line, sizeof(cl_line),
                              "Content-Length: %lld\r\n", (long long)body_len);
        APPEND_STR(cl_line, (size_t)cl_len);
    }

    /* Blank line */
    APPEND_CSTR("\r\n");

    /* Body */
    if (body_s && body_len > 0)
        APPEND_STR(body_s->data, (size_t)body_len);

#undef APPEND_STR
#undef APPEND_CSTR

    void *result = march_string_lit(buf, (int64_t)len);
    free(buf);
    return result;
}

void *march_http_serialize_response(int64_t status, void *headers, void *body) {
    return serialize_response(status, headers, body, 0);
}

/* ── Zero-copy response sending with writev() ─────────────────────────── */

/* Static separator strings used as iovec bases (no copy). */
static const char COLON_SP[] = ": ";
static const char CRLF[]     = "\r\n";

static const char *reason_phrase(int64_t status) {
    switch (status) {
        case 101: return "Switching Protocols";
        case 200: return "OK";
        case 201: return "Created";
        case 204: return "No Content";
        case 301: return "Moved Permanently";
        case 302: return "Found";
        case 304: return "Not Modified";
        case 400: return "Bad Request";
        case 401: return "Unauthorized";
        case 403: return "Forbidden";
        case 404: return "Not Found";
        case 405: return "Method Not Allowed";
        case 500: return "Internal Server Error";
        default:  return "";
    }
}

/* Drive writev() to completion, retrying on EINTR and partial sends. */
static int writev_all(int fd, struct iovec *iov, int iovcnt) {
    while (iovcnt > 0) {
        ssize_t n = writev(fd, iov, iovcnt);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        /* Advance past the bytes that were written. */
        while (n > 0 && iovcnt > 0) {
            if ((size_t)n >= iov->iov_len) {
                n       -= (ssize_t)iov->iov_len;
                iov++;
                iovcnt--;
            } else {
                iov->iov_base = (char *)iov->iov_base + n;
                iov->iov_len -= (size_t)n;
                n = 0;
            }
        }
    }
    return 0;
}

/* Send an HTTP/1.1 response directly to fd using scatter-gather I/O.
 *
 * Builds an iovec array whose entries point directly at:
 *   - a stack-allocated status line  ("HTTP/1.1 200 OK\r\n")
 *   - each header's name/value in-place from their march_string data
 *   - static ": " and "\r\n" literals
 *   - a stack-allocated Content-Length line
 *   - the body's data pointer (no copy)
 *
 * A single writev() syscall sends the lot without ever coalescing into
 * one large buffer.
 *
 * Returns 0 on success, -1 on error. */
int march_http_send_response(int fd, int64_t status, void *headers, void *body) {
    const char *reason = reason_phrase(status);

    march_string *body_s = (march_string *)body;
    int64_t body_len = body_s ? body_s->len : 0;

    /* Count headers so we can size the iovec array exactly. */
    int n_hdrs = 0;
    for (void *c = headers; c; ) {
        if (*(int32_t *)((char *)c + 8) == 0) break;  /* Nil */
        n_hdrs++;
        c = *(void **)((char *)c + 24);
    }

    /* iovec layout:
     *   [0]             status line
     *   [1 .. 4*n_hdrs] name, ": ", value, "\r\n" per header
     *   [4*n+1]         Content-Length line
     *   [4*n+2]         "\r\n" (end of headers blank line)
     *   [4*n+3]         body  (present only when body_len > 0)
     */
    int n_iov = 3 + 4 * n_hdrs + (body_len > 0 ? 1 : 0);
    struct iovec *iov = malloc((size_t)n_iov * sizeof(struct iovec));
    if (!iov) return -1;

    /* Stack buffers for the two generated lines. */
    char status_line[64];
    int sl_len = snprintf(status_line, sizeof(status_line),
                          "HTTP/1.1 %lld %s\r\n", (long long)status, reason);
    char cl_line[48];
    int cl_len = snprintf(cl_line, sizeof(cl_line),
                          "Content-Length: %lld\r\n", (long long)body_len);

    int i = 0;
    iov[i].iov_base = status_line;
    iov[i].iov_len  = (size_t)(sl_len > 0 ? sl_len : 0);
    i++;

    void *cur = headers;
    while (cur) {
        if (*(int32_t *)((char *)cur + 8) == 0) break;  /* Nil */
        void *hdr  = *(void **)((char *)cur + 16);
        void *tail = *(void **)((char *)cur + 24);
        march_string *hname = *(march_string **)((char *)hdr + 16);
        march_string *hval  = *(march_string **)((char *)hdr + 24);
        /* Drop a header that would break its line (see
         * march_response_add_header). */
        if (!march_http_field_ok(hname->data, (size_t)hname->len,
                                 hval->data, (size_t)hval->len)) {
            cur = tail;
            continue;
        }

        iov[i].iov_base = hname->data;       iov[i].iov_len = (size_t)hname->len; i++;
        iov[i].iov_base = (void *)COLON_SP;  iov[i].iov_len = 2;                  i++;
        iov[i].iov_base = hval->data;        iov[i].iov_len = (size_t)hval->len;  i++;
        iov[i].iov_base = (void *)CRLF;      iov[i].iov_len = 2;                  i++;

        cur = tail;
    }

    iov[i].iov_base = cl_line;
    iov[i].iov_len  = (size_t)(cl_len > 0 ? cl_len : 0);
    i++;

    iov[i].iov_base = (void *)CRLF;
    iov[i].iov_len  = 2;
    i++;

    if (body_len > 0) {
        iov[i].iov_base = body_s->data;
        iov[i].iov_len  = (size_t)body_len;
        i++;
    }

    int ret = writev_all(fd, iov, i);
    free(iov);
    return ret;
}

/* ── sendfile() for static files ─────────────────────────────────────── */

static const char *content_type_for_ext(const char *path) {
    const char *ext = strrchr(path, '.');
    if (!ext) return "application/octet-stream";
    if (strcmp(ext, ".html") == 0 || strcmp(ext, ".htm")  == 0) return "text/html";
    if (strcmp(ext, ".css")  == 0)                               return "text/css";
    if (strcmp(ext, ".js")   == 0)                               return "application/javascript";
    if (strcmp(ext, ".json") == 0)                               return "application/json";
    if (strcmp(ext, ".png")  == 0)                               return "image/png";
    if (strcmp(ext, ".jpg")  == 0 || strcmp(ext, ".jpeg") == 0)  return "image/jpeg";
    if (strcmp(ext, ".gif")  == 0)                               return "image/gif";
    if (strcmp(ext, ".svg")  == 0)                               return "image/svg+xml";
    if (strcmp(ext, ".ico")  == 0)                               return "image/x-icon";
    if (strcmp(ext, ".txt")  == 0)                               return "text/plain";
    if (strcmp(ext, ".pdf")  == 0)                               return "application/pdf";
    if (strcmp(ext, ".wasm") == 0)                               return "application/wasm";
    if (strcmp(ext, ".webp") == 0)                               return "image/webp";
    return "application/octet-stream";
}

/* Transfer a file to client_fd with zero-copy kernel I/O.
 *
 * 1. Opens the file and fstat()s it for size.
 * 2. Sends "HTTP/1.1 200 OK", Content-Type, Content-Length, and the blank
 *    separator line via writev() — no heap allocation for headers.
 * 3. Sends the file body via sendfile() on Linux/macOS, falling back to a
 *    read/write loop on other platforms.
 *
 * Returns 0 on success, -1 on error (errno set). */
int march_http_send_file(int client_fd, const char *path) {
    int file_fd = open(path, O_RDONLY);
    if (file_fd < 0) return -1;

    struct stat st;
    if (fstat(file_fd, &st) < 0) { close(file_fd); return -1; }

    off_t        file_size = st.st_size;
    const char  *ct        = content_type_for_ext(path);

    /* Build and send headers with writev (all stack storage). */
    char status_line[] = "HTTP/1.1 200 OK\r\n";
    char ct_line[160];
    int  ct_len = snprintf(ct_line, sizeof(ct_line),
                           "Content-Type: %s\r\n", ct);
    char cl_line[48];
    int  cl_len = snprintf(cl_line, sizeof(cl_line),
                           "Content-Length: %lld\r\n", (long long)file_size);
    char end_hdr[] = "\r\n";

    struct iovec iov[4];
    iov[0].iov_base = status_line;  iov[0].iov_len = sizeof(status_line) - 1;
    iov[1].iov_base = ct_line;      iov[1].iov_len = (size_t)(ct_len > 0 ? ct_len : 0);
    iov[2].iov_base = cl_line;      iov[2].iov_len = (size_t)(cl_len > 0 ? cl_len : 0);
    iov[3].iov_base = end_hdr;      iov[3].iov_len = 2;

    if (writev_all(client_fd, iov, 4) < 0) { close(file_fd); return -1; }

    if (file_size == 0) { close(file_fd); return 0; }

    /* Send file body: kernel transfers pages directly without a userspace copy. */
    int ret = 0;

#if defined(__linux__)
    {
        off_t offset    = 0;
        off_t remaining = file_size;
        while (remaining > 0) {
            ssize_t sent = sendfile(client_fd, file_fd, &offset, (size_t)remaining);
            if (sent < 0) {
                if (errno == EINTR) continue;
                ret = -1; break;
            }
            remaining -= sent;
        }
    }
#elif defined(__APPLE__)
    {
        off_t offset    = 0;
        off_t remaining = file_size;
        while (remaining > 0) {
            off_t len = remaining;
            /* sendfile(int fd, int s, off_t offset, off_t *len, hdtr, flags) */
            int r = sendfile(file_fd, client_fd, offset, &len, NULL, 0);
            if (r < 0 && errno != EAGAIN) {
                if (errno == EINTR) continue;
                ret = -1; break;
            }
            offset    += len;
            remaining -= len;
        }
    }
#else
    /* Generic fallback: read/write loop. */
    {
        char    buf[65536];
        off_t   remaining = file_size;
        while (remaining > 0) {
            size_t  to_read = remaining > (off_t)sizeof(buf)
                              ? sizeof(buf) : (size_t)remaining;
            ssize_t nr = read(file_fd, buf, to_read);
            if (nr < 0) { if (errno == EINTR) continue; ret = -1; break; }
            if (nr == 0) break;
            ssize_t w = 0;
            while (w < nr) {
                ssize_t nw = write(client_fd, buf + w, (size_t)(nr - w));
                if (nw < 0) { if (errno == EINTR) continue; ret = -1; break; }
                w += nw;
            }
            if (ret < 0) break;
            remaining -= nr;
        }
    }
#endif

    close(file_fd);
    return ret;
}

/* ── HTTP server accept loop ──────────────────────────────────────────── */

typedef struct {
    void *pipeline;       /* compiled March function: Conn -> Conn */
    int   client_fd;
    int   is_tls;         /* accepted on the HTTPS listener */
} conn_thread_arg_t;

/* See march_http_internal.h: the compiled `Conn -> Unit` deep drop the
 * stdlib hands to march_http_server_listen, applied to every handler result
 * once its response bytes are out of the iovecs. */
extern _Atomic int g_http_shutdown;
void *g_march_http_release_clo = NULL;

/* spawn_n mode (march_http_server_spawn_n): the child stops after this many
 * handled requests.  0 means no limit (every other server).  Every handler
 * result in both server paths passes through march_http_release_conn once,
 * after its response bytes are written, so that is where requests are
 * counted. */
static _Atomic int64_t g_spawn_n_served  = 0;
static          int64_t g_spawn_n_target = 0;
/* Write end of the spawn_n readiness pipe, or -1.  The child's listen
 * writes one byte to it once the port is bound (march_http_signal_ready). */
static          int     g_spawn_n_ready_wr = -1;

void march_http_signal_ready(void) {
    int fd = g_spawn_n_ready_wr;
    if (fd < 0) return;
    g_spawn_n_ready_wr = -1;
    char ready = 1;
    (void)write(fd, &ready, 1);
    close(fd);
}

void march_http_release_conn(void *conn) {
    if (!conn) return;
    void *clo = g_march_http_release_clo;
    if (clo) {
        closure_fn_t fn = *(closure_fn_t *)((char *)clo + 16);
        /* The compiled apply-fn consumes one $clo reference per call (same
         * contract as the pipeline closure above). */
        march_incrc_local(clo);
        (void)fn(clo, conn);
    }
    if (g_spawn_n_target > 0
        && atomic_fetch_add(&g_spawn_n_served, 1) + 1 >= g_spawn_n_target)
        atomic_store_explicit(&g_http_shutdown, 1, memory_order_relaxed);
}

/* An atom's i64 value — must match the compiler's Llvm_ctx.atom_hash (and
 * march_atom_of_name in march_runtime.c) bit for bit: FNV-1a 64-bit of the
 * name, bit63 forced equal to bit62, bit0 forced to 1.  Used to intern atom
 * names as stable i64 values for pattern matching. */
static int64_t fnv1a_64_str(const char *s, size_t len) {
    uint64_t h = UINT64_C(0xcbf29ce484222325);
    const uint64_t prime = UINT64_C(0x100000001b3);
    for (size_t i = 0; i < len; i++) {
        h ^= (uint8_t)s[i];
        h *= prime;
    }
    uint64_t bit62 = (h >> 62) & 1;
    h = (h & UINT64_C(0x7FFFFFFFFFFFFFFF)) | (bit62 << 63) | UINT64_C(1);
    return (int64_t)h;
}

/* Convert an HTTP method string to a March atom (i64 FNV-1a hash).
 * March atoms are lowercase: GET → :get, POST → :post, etc.
 * The hash is computed on the lowercase atom name to match the compiler. */
static int64_t method_string_to_atom(const char *s, size_t len) {
    /* Fast path: compare against known methods, return hash of lowercase name */
    if (len == 3 && memcmp(s, "GET", 3) == 0)
        return fnv1a_64_str("get", 3);
    if (len == 4 && memcmp(s, "POST", 4) == 0)
        return fnv1a_64_str("post", 4);
    if (len == 3 && memcmp(s, "PUT", 3) == 0)
        return fnv1a_64_str("put", 3);
    if (len == 5 && memcmp(s, "PATCH", 5) == 0)
        return fnv1a_64_str("patch", 5);
    if (len == 6 && memcmp(s, "DELETE", 6) == 0)
        return fnv1a_64_str("delete", 6);
    if (len == 4 && memcmp(s, "HEAD", 4) == 0)
        return fnv1a_64_str("head", 4);
    if (len == 7 && memcmp(s, "OPTIONS", 7) == 0)
        return fnv1a_64_str("options", 7);
    if (len == 5 && memcmp(s, "TRACE", 5) == 0)
        return fnv1a_64_str("trace", 5);
    if (len == 7 && memcmp(s, "CONNECT", 7) == 0)
        return fnv1a_64_str("connect", 7);
    /* Unknown method: convert to lowercase and hash */
    char lower[64];
    size_t n = len < 63 ? len : 63;
    for (size_t i = 0; i < n; i++)
        lower[i] = (char)tolower((unsigned char)s[i]);
    lower[n] = '\0';
    return fnv1a_64_str(lower, n);
}

/* Split a path string on "/" into a March List(String).
 * Empty segments are filtered out: "/users/42" → ["users", "42"], "/" → [].
 * Builds the list in forward order by collecting segments first. */
/* The constant parts of every Conn, shared instead of allocated per request:
 * `Nil` (no response headers, no assigns, no path segments), `""` (no query,
 * no body, the empty response body) and `NoUpgrade`.  Immortal, like
 * g_send_some_cell in march_runtime.c: march_decrc skips them, FBIP's rc == 1
 * test is false so nothing reuses them in place, and they hold no children.
 * Six to eight allocations and frees per request, gone. */
static int64_t g_conn_nil[2] __attribute__((aligned(16))) = { MARCH_RC_IMMORTAL, 0 };
static int64_t g_conn_no_upgrade[2] __attribute__((aligned(16))) = { MARCH_RC_IMMORTAL, 0 };
static struct {
    int64_t rc; int32_t tag; int32_t pad; int64_t len; char data[8];
} g_conn_empty_str __attribute__((aligned(16))) = {
    MARCH_RC_IMMORTAL, MARCH_STRING_TAG, 0, 0, { 0 } };
#define CONN_NIL        ((void *)g_conn_nil)
#define CONN_NO_UPGRADE ((void *)g_conn_no_upgrade)
#define CONN_EMPTY_STR  ((void *)&g_conn_empty_str)

/* Header names a client usually sends, in the spelling it usually sends them.
 * A request header whose name is byte-for-byte one of these shares an
 * immortal string instead of getting its own: one allocation fewer per such
 * header, and the Conn sees exactly the bytes the client sent. */
static const char *const conn_common_names[] = {
    "Host", "User-Agent", "Accept", "Accept-Language", "Accept-Encoding",
    "Connection", "Cookie", "Content-Type", "Content-Length", "Referer",
    "Origin", "Authorization", "Cache-Control", "Upgrade-Insecure-Requests",
    "Sec-Fetch-Dest", "Sec-Fetch-Mode", "Sec-Fetch-Site", "Sec-Fetch-User",
    "If-None-Match", "If-Modified-Since", "X-Requested-With", "X-Request-Id",
    "X-Forwarded-For", "X-Forwarded-Proto", "Upgrade", "Pragma",
    "host", "user-agent", "accept", "accept-language", "accept-encoding",
    "connection", "cookie", "content-type", "content-length", "referer",
    "origin", "authorization", "cache-control", "x-request-id",
};
#define CONN_COMMON_N (sizeof conn_common_names / sizeof conn_common_names[0])
static void *conn_common_cells[CONN_COMMON_N];

static void *conn_header_name(const char *name, size_t len) {
    for (size_t i = 0; i < CONN_COMMON_N; i++) {
        const char *c = conn_common_names[i];
        if (c[0] == name[0] && strlen(c) == len && memcmp(c, name, len) == 0)
            return march_string_lit_static(c, (int64_t)len, &conn_common_cells[i]);
    }
    return march_string_lit(name, (int64_t)len);
}

static void *split_path_info(const char *path, size_t path_len) {
    /* Collect segment start/length pairs on the stack */
    const char *segs[256];
    size_t seg_lens[256];
    int seg_count = 0;

    size_t i = 0;
    while (i < path_len && seg_count < 256) {
        /* Skip slashes */
        while (i < path_len && path[i] == '/') i++;
        if (i >= path_len) break;
        /* Find end of segment */
        size_t start = i;
        while (i < path_len && path[i] != '/') i++;
        size_t slen = i - start;
        if (slen > 0) {
            segs[seg_count] = path + start;
            seg_lens[seg_count] = slen;
            seg_count++;
        }
    }

    /* Build list in reverse so Cons nesting is correct (forward order) */
    void *list = CONN_NIL;
    for (int j = seg_count - 1; j >= 0; j--) {
        void *s = march_string_lit(segs[j], (int64_t)seg_lens[j]);
        list = make_cons(s, list);
    }
    return list;
}

/* Build a NoUpgrade value: tag=0, no fields. */
static void *make_no_upgrade(void) {
    return march_alloc(16);  /* tag defaults to 0 */
}

/* Build a March Bool value for a field of a Boxed ADT, where Bool is stored
 * as a raw i64 0/1 — NOT as a heap object, despite what this function used to
 * claim ("March Bools are heap objects with just a header").
 *
 * The old heap-allocating version was not, as first reported, the cause of the
 * empty-200 outage: `halted` is tested by its LOW BIT (the emitted IR for
 * HttpServer.run_pipeline does `trunc i64 %x to i1`), and march_alloc's
 * pointers are always 16-byte aligned, so even — the pointer read as `false`
 * and the pipeline ran. Verified by restoring it: 20/20 requests correct.
 *
 * It is still wrong, and fixed rather than left alone, for two reasons: it
 * makes correctness depend on a pointer-parity coincidence that any allocator
 * change would silently break, and any consumer that treats the field as a
 * real Bool (equality, printing, handing it to March code) sees a pointer
 * instead of 0/1. It also malloc'd 16 bytes per request to encode one bit. */
static void *make_bool(int value) {
    return (void *)(intptr_t)(value ? 1 : 0);
}

/* Build a March Int heap value: tag=0, one int64 field at offset 16. */
static void *make_int(int64_t value) {
    void *i = march_alloc(16 + 8);
    *(int64_t *)((char *)i + 16) = value;
    return i;
}

/* What a TCP_BORROWED box's spare word points at starts with this: the
 * function that drops the box's hold on it, which also says what it is. */
typedef struct {
    void (*release)(void *spare);
} box_spare_t;

/* march_handle_dtor, for a box whose spare is still set. */
static void box_spare_free(void *spare) {
    ((box_spare_t *)spare)->release(spare);
}

/* What HttpServer.peer_addr, scheme and http_version answer. Written once,
 * before any handler can see the box, and freed with it: readers need no
 * lock, and a Conn kept after its connection closed still answers. Nothing
 * here is found by descriptor, so connections that share one (HTTP/3 over
 * one UDP socket) can each have their own. */
typedef struct {
    box_spare_t spare;                 /* first */
    int32_t     version;               /* MARCH_HTTP_V1, _V2 or _V3 */
    int32_t     tls;
    char        peer[INET6_ADDRSTRLEN];
} conn_meta_t;

static void conn_meta_release(void *spare) { free(spare); }

/* [sock]'s metadata, or NULL for a Socket no server made (test_conn's). */
static const conn_meta_t *conn_meta(void *sock) {
    if (march_handle_kind(sock) != MARCH_HANDLE_TCP_BORROWED) return NULL;
    box_spare_t *s = (box_spare_t *)MARCH_HANDLE_SPARE(sock);
    return s && s->release == conn_meta_release ? (const conn_meta_t *)s : NULL;
}

/* The Socket every Conn of one connection shares (HttpServer.Conn's first
 * field): a TCP_BORROWED handle box over [fd], made once per connection.
 * The server owns the fd; the box never closes it. */
void *march_http_conn_sock(int fd, const struct sockaddr *peer, int tls, int version) {
    conn_meta_t *m = calloc(1, sizeof *m);
    /* Going on without it would answer "http" for a TLS connection. */
    if (!m) { fprintf(stderr, "march: out of memory (HTTP connection)\n"); abort(); }
    m->spare.release = conn_meta_release;
    m->version = version;
    m->tls = tls != 0;
    format_ip(peer, m->peer);
    march_handle_set_spare_free(box_spare_free);   /* before any box holds a spare */
    void *box = march_handle_new(MARCH_HANDLE_TCP_BORROWED, (int64_t)fd, 1);  /* aux 1: borrowed (Socket.borrow) */
    MARCH_HANDLE_SPARE(box) = m;
    return box;
}

void *march_http_conn_peer(void *sock) {
    const conn_meta_t *m = conn_meta(sock);
    const char *p = m ? m->peer : "";
    return march_string_lit(p, (int64_t)strlen(p));
}

int64_t march_http_conn_is_tls(void *sock) {
    const conn_meta_t *m = conn_meta(sock);
    return m && m->tls;
}

int64_t march_http_conn_version(void *sock) {
    const conn_meta_t *m = conn_meta(sock);
    return m ? m->version : MARCH_HTTP_V1;
}

/* The connection is over: close its box, so a Conn a handler kept (sent to
 * a task, stored) reaches no descriptor, and drop the server's reference.
 * Call it before the fd is closed, so the number cannot be reused under a
 * box that still names it: the close drains, waking and waiting out a use
 * still in flight (a task parked in Socket.recv on a kept Conn), which would
 * otherwise go on with the number after the server closes it and the next
 * accept reuses it. NULL (no request was ever built) is a no-op. */
#define MARCH_BORROWED_DRAIN_MS 2000
void march_http_conn_sock_done(void *sock) {
    if (!sock) return;
    int drained = (int)march_handle_close_drain(sock, MARCH_BORROWED_DRAIN_MS);
    /* Timed out: the sticky cancel stayed; the caller closes the fd next. */
    if (!drained) march_handle_fd_closing((int64_t)(uint32_t)MARCH_HANDLE_RAW(sock));
    march_decrc(sock);
}

/* The connection's fd moves on (to a WebSocket thread) instead of closing:
 * close its Conns' box without draining or shutting the fd down. */
void march_http_conn_sock_handoff(void *sock) {
    if (!sock) return;
    (void)march_handle_close(sock);
    march_decrc(sock);
}

/* Build a full 13-field Conn heap object.
 * Conn is a single-constructor ADT: tag=0, 13 fields at offsets 16..112.
 * Total size: 16 (header) + 13*8 (fields) = 120 bytes.
 * Field 0 is the connection's Socket, a TCP_BORROWED handle box; the Conn
 * owns the reference passed in [sock].
 * Field 1 (method) is now an i64 atom hash (not a Method ADT pointer). */
static void *make_conn(void *sock, int64_t method, void *path, void *path_info,
                        void *query_string, void *req_headers, void *req_body,
                        int64_t resp_status, void *resp_headers, void *resp_body,
                        void *halted, void *assigns, void *upgrade) {
    void *c = march_alloc(16 + 13 * 8);
    /* tag = 0 (single constructor), set by march_alloc's header init */
    char *base = (char *)c;
    *(void **)(base + 16)    = sock;           /* field 0: Socket (borrowed box) */
    *(int64_t *)(base + 24)  = method;         /* field 1: method (atom i64) */
    *(void **)(base + 32)    = path;           /* field 2: path */
    *(void **)(base + 40)    = path_info;      /* field 3: path_info */
    *(void **)(base + 48)    = query_string;   /* field 4: query_string */
    *(void **)(base + 56)    = req_headers;    /* field 5: request headers */
    *(void **)(base + 64)    = req_body;       /* field 6: request body */
    *(int64_t *)(base + 72)  = resp_status;    /* field 7: response status */
    *(void **)(base + 80)    = resp_headers;   /* field 8: response headers */
    *(void **)(base + 88)    = resp_body;      /* field 9: response body */
    *(void **)(base + 96)    = halted;         /* field 10: halted? */
    *(void **)(base + 104)   = assigns;        /* field 11: assigns */
    *(void **)(base + 112)   = upgrade;        /* field 12: upgrade */
    return c;
}

/* Find the Sec-WebSocket-Key header value from a March List(Header).
 * Returns the march_string* value if found, NULL otherwise. */
/* find_ws_key_header: defined as static inline in march_http_internal.h */

/* Determine whether the request wants keep-alive.
 * HTTP/1.1 defaults to keep-alive; HTTP/1.0 defaults to close.
 * An explicit Connection header overrides the default in either direction.
 * raw_s:       the raw request march_string (used for version detection).
 * req_headers: parsed March List(Header). */
/* Set by the SIGTERM/SIGINT handler (defined with the accept loop below).
 * Connection threads read it so a graceful stop is not held up by keep-alive
 * connections: see the idle wait in connection_thread. */
extern _Atomic int g_http_shutdown;

static int detect_keep_alive(void *raw_s, void *req_headers) {
    int keep_alive = 1;   /* optimistic default: HTTP/1.1 */

    /* Scan the first line (bounded to 200 bytes) for "HTTP/1.x". */
    march_string *rs = (march_string *)raw_s;
    size_t scan_len = (size_t)rs->len < 200 ? (size_t)rs->len : 200;
    for (size_t i = 0; i + 7 < scan_len; i++) {
        if (memcmp(rs->data + i, "HTTP/1.", 7) == 0) {
            keep_alive = (i + 7 < scan_len && rs->data[i + 7] != '0');
            break;
        }
    }

    /* Connection header overrides the version default. */
    void *cur = req_headers;
    while (cur) {
        if (*(int32_t *)((char *)cur + 8) == 0) break;  /* Nil */
        void *hdr  = *(void **)((char *)cur + 16);
        void *tail = *(void **)((char *)cur + 24);
        march_string *hname = *(march_string **)((char *)hdr + 16);
        if (hname->len == 10 && istrncmp(hname->data, "connection", 10) == 0) {
            march_string *hval = *(march_string **)((char *)hdr + 24);
            if (hval->len >= 5  && istrncmp(hval->data, "close",      5)  == 0)
                keep_alive = 0;
            else if (hval->len >= 10 && istrncmp(hval->data, "keep-alive", 10) == 0)
                keep_alive = 1;
            break;
        }
        cur = tail;
    }
    return keep_alive;
}

/* Populate `resp` with an HTTP/1.1 response, appending an explicit Connection
 * header.  Resets resp->iov_count to 0 but does NOT touch resp->scratch_used,
 * so callers can carry the scratch offset forward across a batch of responses
 * without the TLS scratch regions overlapping.
 *
 * keep_alive=1 → "Connection: keep-alive"
 * keep_alive=0 → "Connection: close"
 * head_only=1 → omit the body and the generated Content-Length. */
void march_populate_response_ka(march_response_t *resp,
                                 int64_t status, void *headers,
                                 void *body, int keep_alive, int head_only,
                                 const char *alt_svc) {
    resp->iov_count = 0;   /* reset iovecs only; scratch_used carries forward */

    /* Status line (static string for common codes, scratch for others). */
    march_response_set_status(resp, (int)status);

    /* User-supplied response headers from the March pipeline. */
    void *cur = headers;
    while (cur) {
        if (*(int32_t *)((char *)cur + 8) == 0) break;  /* Nil */
        void *hdr  = *(void **)((char *)cur + 16);
        void *tail = *(void **)((char *)cur + 24);
        march_string *hname = *(march_string **)((char *)hdr + 16);
        march_string *hval  = *(march_string **)((char *)hdr + 24);
        march_response_add_header(resp,
                                  hname->data, (size_t)hname->len,
                                  hval->data,  (size_t)hval->len);
        if (alt_svc && hname->len == 7 && istrncmp(hname->data, "alt-svc", 7) == 0)
            alt_svc = NULL;                  /* the handler knows better */
        cur = tail;
    }

    /* Date header (cached, zero syscall cost on most requests). */
    march_response_add_date_header(resp);

    if (alt_svc) march_response_add_header(resp, "Alt-Svc", 7, alt_svc, strlen(alt_svc));

    /* Connection header. */
    if (keep_alive)
        march_response_add_header(resp, "Connection", 10, "keep-alive", 10);
    else
        march_response_add_header(resp, "Connection", 10, "close", 5);

    /* For HEAD, any explicit Content-Length describes the corresponding GET.
     * The size of the response body supplied to this handler cannot tell us
     * that size (some handlers generate no body for HEAD). */
    if (head_only) {
        march_response_end_headers(resp);
        return;
    }

    /* Body — also appends Content-Length and the header-terminating CRLF. */
    march_string *body_s = (march_string *)body;
    march_response_set_body(resp,
                             body_s ? body_s->data : NULL,
                             body_s ? (size_t)body_s->len : 0);
}

/* Like march_http_send_response() but uses the zero-copy response builder
 * (march_response_t) and appends an explicit Connection header.
 *
 * Benefits over the old malloc-based path:
 *   - No per-request heap allocation (fixed iovec array in march_response_t)
 *   - Pre-serialized status lines for common codes (200/400/404/500)
 *   - Cached Date header (refreshed at most once/second, no gmtime() cost)
 *   - Thread-local scratch buffer for Content-Length digits
 *
 * The public march_http_send_response() signature is unchanged. */
int march_send_response_with_ka(int fd, int64_t status, void *headers,
                                 void *body, int keep_alive, int head_only) {
    march_response_t resp;
    resp.iov_count    = 0;
    resp.scratch_used = 0;
    march_populate_response_ka(&resp, status, headers, body, keep_alive, head_only, NULL);
    return march_response_send(&resp, fd);
}

void march_http_send_handler_error(int fd, int head_only) {
    void *body = head_only ? NULL : march_string_lit("Internal Server Error", 21);
    march_send_response_with_ka(fd, 500, NULL, body, 0, head_only);
    if (body) march_decrc(body);
}

/* ── Pipelining helpers ─────────────────────────────────────────────── */

/* closure_fn_t is defined in march_http_internal.h */

/* Maximum pipelined requests parsed from a single buffer slice. */
#define PIPELINE_BATCH 32

/* Detect keep-alive directly from a parsed SIMD request (avoids building
 * March string objects just to scan them). */
int march_detect_keep_alive_simd(const march_http_request_t *req) {
    /* Default: HTTP/1.1 → keep-alive, HTTP/1.0 → close */
    int keep_alive = (req->minor_version >= 1);
    /* Connection header overrides */
    for (size_t i = 0; i < req->num_headers; i++) {
        const march_http_header_t *h = &req->headers[i];
        if (h->name_len == 10 && istrncmp(h->name, "connection", 10) == 0) {
            if (h->value_len >= 5 && istrncmp(h->value, "close", 5) == 0)
                keep_alive = 0;
            else if (h->value_len >= 10 && istrncmp(h->value, "keep-alive", 10) == 0)
                keep_alive = 1;
            break;
        }
    }
    return keep_alive;
}

/* Build a March Conn heap object directly from a parsed SIMD request.
 * Avoids the intermediate Ok(tuple(...)) allocation that the legacy
 * march_http_parse_request() path uses. */
void *march_conn_from_parsed(const march_http_request_t *req,
                              const char *buf, size_t buf_len,
                              void *sock) {
    /* Method string → atom i64 hash (e.g. "GET" → hash(:GET)) */
    int64_t method = method_string_to_atom(req->method, req->method_len);

    /* Path + query split */
    const char *qmark = memchr(req->path, '?', req->path_len);
    void  *path_str, *query_str;
    size_t path_len;
    if (qmark) {
        path_len  = (size_t)(qmark - req->path);
        path_str  = march_string_lit(req->path, (int64_t)path_len);
        query_str = march_string_lit(qmark + 1,
                        (int64_t)(req->path_len - path_len - 1));
    } else {
        path_len  = req->path_len;
        path_str  = march_string_lit(req->path, (int64_t)path_len);
        query_str = CONN_EMPTY_STR;
    }

    /* path_info List(String) */
    void *path_info = split_path_info(req->path, path_len);

    /* Request headers → March List(Header) */
    void *headers = CONN_NIL;
    for (size_t i = 0; i < req->num_headers; i++) {
        const march_http_header_t *h = &req->headers[i];
        void *hname = h->name_len ? conn_header_name(h->name, h->name_len)
                                  : CONN_EMPTY_STR;
        void *hval  = march_string_lit(h->value, (int64_t)h->value_len);
        headers     = make_cons(make_header(hname, hval), headers);
    }

    /* Request body — the body march_http_parse_pipelined attached: the
     * Content-Length bytes, or a chunked body decoded. */
    (void)buf;
    (void)buf_len;
    void *req_body = req->body_len > 0 ? march_http_body_string(req) : CONN_EMPTY_STR;

    march_incrc(sock);                    /* the Conn's own reference */
    return make_conn(
        sock, method, path_str, path_info, query_str,
        headers, req_body,
        0, CONN_NIL, CONN_EMPTY_STR,
        make_bool(0), CONN_NIL, CONN_NO_UPGRADE
    );
}

/* What Conns made from one kept request head (march_h2_head_t.user) share:
 * the method atom, the header list, and the parts of the last path asked for
 * with it.  This holds a reference to each value, so a handler never finds
 * one uniquely owned and never writes to it in place; the counts are touched
 * with the atomic calls only, because handlers drop theirs on other threads. */
typedef struct {
    int64_t method;
    void   *headers;
    char   *path;          /* the request path these three came from; NULL: none */
    size_t  path_len;
    void   *path_str, *query_str, *path_info;
} h2_shared_t;

/* Release a List(String), or with [headers] a List(Header): cells are
 * counted one by one, so stop at the first that something else still holds. */
static void drop_list(void *list, int headers) {
    while (*(int32_t *)((char *)list + 8) != 0) {
        void *item = *(void **)((char *)list + 16);
        void *tail = *(void **)((char *)list + 24);
        if (!march_decrc_freed(list)) return;
        if (headers) {
            void *name  = *(void **)((char *)item + 16);
            void *value = *(void **)((char *)item + 24);
            if (march_decrc_freed(item)) { march_decrc(name); march_decrc(value); }
        } else {
            march_decrc(item);
        }
        list = tail;
    }
}

static void h2_shared_drop_path(h2_shared_t *u) {
    if (!u->path) return;
    march_decrc(u->path_str);
    march_decrc(u->query_str);
    drop_list(u->path_info, 0);
    free(u->path);
    u->path = NULL;
}

static void h2_shared_free(void *p) {
    h2_shared_t *u = p;
    h2_shared_drop_path(u);
    drop_list(u->headers, 1);
    free(u);
}

/* Paths longer than this are not worth remembering. */
#define H2_SHARED_PATH_MAX 1024u

/* The same Conn from an HTTP/2 request (march_h2_conn.c): method and path
 * from the pseudo-headers, the fields already lowercase (:authority is the
 * host field), the body whole.  Strings are copied; [r] may be freed after.
 * Runs on the connection's thread. */
void *march_conn_from_h2(const march_h2_request_t *r, void *sock) {
    march_h2_head_t *h = r->shared;
    h2_shared_t *u = h->user;
    int64_t method;
    void *headers;
    if (u) {
        method  = u->method;
        headers = u->headers;
    } else {
        method  = method_string_to_atom(r->method, r->method_len);
        headers = CONN_NIL;
        for (size_t i = 0; i < r->nfields; i++) {
            const march_h2_field_t *f = &r->fields[i];
            void *hname = conn_header_name(f->name, f->name_len);
            void *hval  = march_string_lit(f->value, (int64_t)f->value_len);
            headers     = make_cons(make_header(hname, hval), headers);
        }
        if (h->kept && (u = calloc(1, sizeof *u)) != NULL) {
            u->method    = method;
            u->headers   = headers;
            h->user      = u;
            h->user_free = h2_shared_free;
        }
    }
    void *path_str, *query_str, *path_info;
    if (u && u->path && u->path_len == r->path_len && memcmp(u->path, r->path, r->path_len) == 0) {
        path_str = u->path_str; query_str = u->query_str; path_info = u->path_info;
    } else {
        const char *qmark = memchr(r->path, '?', r->path_len);
        size_t path_len = qmark ? (size_t)(qmark - r->path) : r->path_len;
        path_str  = march_string_lit(r->path, (int64_t)path_len);
        query_str = qmark ? march_string_lit(qmark + 1, (int64_t)(r->path_len - path_len - 1))
                          : CONN_EMPTY_STR;
        path_info = split_path_info(r->path, path_len);
        char *copy = u && r->path_len <= H2_SHARED_PATH_MAX ? malloc(r->path_len) : NULL;
        if (copy) {
            memcpy(copy, r->path, r->path_len);
            h2_shared_drop_path(u);
            u->path = copy; u->path_len = r->path_len;
            u->path_str = path_str; u->query_str = query_str; u->path_info = path_info;
        }
    }
    /* What the shared record holds keeps its own reference. */
    if (u) march_incrc(headers);
    if (u && u->path && u->path_str == path_str) {
        march_incrc(path_str); march_incrc(query_str); march_incrc(path_info);
    }
    void *req_body = r->body_len > 0 ? march_string_lit((const char *)r->body, (int64_t)r->body_len)
                                     : CONN_EMPTY_STR;
    march_incrc(sock);
    return make_conn(sock, method, path_str, path_info, query_str, headers, req_body,
                     0, CONN_NIL, CONN_EMPTY_STR, make_bool(0), CONN_NIL, CONN_NO_UPGRADE);
}

/* A request handler panicked (march_http_call_pipeline): say so on stderr,
 * one write, and release the message. */
void march_http_log_handler_panic(void *msg) {
    march_string *m = (march_string *)msg;
    static const char pre[] = "march: HTTP handler panicked (answered 500, connection closed): ";
    size_t pl = sizeof pre - 1, ml = (size_t)m->len;
    char stackbuf[512];
    char *buf = pl + ml + 1 <= sizeof stackbuf ? stackbuf : (char *)malloc(pl + ml + 1);
    if (buf) {
        memcpy(buf, pre, pl);
        memcpy(buf + pl, m->data, ml);
        buf[pl + ml] = '\n';
        ssize_t w = write(2, buf, pl + ml + 1);
        (void)w;
        if (buf != stackbuf) free(buf);
    }
    march_decrc(m);
}

static _Thread_local march_http_hints_t *thread_http_hints;

void *march_http_call_request(closure_fn_t fn, void *pipeline, void *conn,
                              march_http_hints_t *hints) {
    march_proc *proc = march_sched_current();
    march_http_hints_t **slot = proc ? &proc->http_hints : &thread_http_hints;
    march_http_hints_t *previous = *slot;
    *slot = hints;
    void *result = march_http_call_pipeline(fn, pipeline, conn);
    *slot = previous;
    return result;
}

void march_http_send_early_hints(void *sock, void *headers) {
    march_proc *proc = march_sched_current();
    march_http_hints_t *hints = proc ? proc->http_hints : thread_http_hints;
    if (!hints || sock != hints->sock || hints->failed) return;

    march_string *wire = serialize_response(103, headers, NULL, 1);
    if (wire->len > 0) {
        struct iovec iov = { wire->data, (size_t)wire->len };
        if ((hints->flush && hints->flush(hints->flush_arg) < 0)
            || march_http_write_iov(hints->fd, hints->tls, &iov, 1) < 0)
            hints->failed = 1;
    }
    march_decrc(wire);
}

/* Process a single parsed request through the March pipeline and send
 * the response.  Returns: 1 = keep going, 0 = close connection, -1 = error. */
int march_process_one_request(int fd, void *sock, void *pipeline, closure_fn_t fn,
                               const march_http_request_t *req,
                               const char *buf, size_t buf_len) {
    int head_only = march_http_request_is_head(req);
    int keep_alive = march_detect_keep_alive_simd(req)
                     && !atomic_load_explicit(&g_http_shutdown, memory_order_relaxed);
    void *conn = march_conn_from_parsed(req, buf, buf_len, sock);

    /* Call the pipeline.  The compiled apply-fn CONSUMES one reference to the
     * closure (its body opens with march_decrc_local($clo)), so the caller must
     * hand it a fresh one per call — otherwise the server's single long-lived
     * pipeline closure is freed after the first request and request #2
     * dereferences freed memory (SIGSEGV).  The previous "held for the full
     * connection lifetime, no per-request RC bump needed" comment here assumed
     * the opposite contract. */
    march_incrc_local(pipeline);
    march_http_hints_t hints = { .sock = sock, .fd = fd };
    void *result_conn = march_http_call_request(fn, pipeline, conn,
                                               req->minor_version ? &hints : NULL);
    if (hints.failed) {
        if (result_conn) march_http_release_conn(result_conn);
        return -1;
    }

    if (!result_conn) {
        march_http_send_handler_error(fd, head_only);
        return -1;
    }

    /* WebSocket upgrade check */
    char    *rc          = (char *)result_conn;
    void    *upgrade_val = *(void **)(rc + 112);
    int32_t  upgrade_tag = *(int32_t *)((char *)upgrade_val + 8);
    if (upgrade_tag == 1) {
        void *ws_closure = *(void **)((char *)upgrade_val + 16);
        void *ws_key     = find_ws_key_header(*(void **)(rc + 56));
        if (!ws_key) {
            /* Not a WebSocket handshake: 400 and close (RFC 6455 4.2.1). */
            size_t      len  = 0;
            const char *resp = march_http_reject_response(MARCH_HTTP_PARSE_BAD, &len);
            (void)send(fd, resp, len, 0);
            shutdown(fd, SHUT_WR);
        } else {
            march_ws_handshake((int64_t)fd, ws_key);
            void *ws_box;
            void *ws_sock = march_ws_sock_new((int64_t)fd, &ws_box);
            /* The handler call consumes one closure reference; the result
             * Conn's `upgrade` field still owns another, released below. */
            march_incrc(ws_closure);
            call_closure1(ws_closure, ws_sock);
            march_ws_sock_done(ws_box);
        }
        march_http_release_conn(result_conn);
        return -1;  /* WebSocket took over — close HTTP loop */
    }

    /* Send response */
    int64_t resp_status  = *(int64_t *)(rc + 72);
    void   *resp_headers = *(void **)(rc + 80);
    void   *resp_body    = *(void **)(rc + 88);
    if (resp_status == 0) resp_status = 200;

    int sent = march_send_response_with_ka(fd, resp_status, resp_headers,
                                           resp_body, keep_alive, head_only);
    /* The response is fully written (or failed): nothing references the
     * result's strings any more. */
    march_http_release_conn(result_conn);
    if (sent < 0)
        return -1;

    return keep_alive ? 1 : 0;
}

/* ── Connection worker ─────────────────────────────────────────────── */

/* Per-connection read buffer size.  Large enough to hold many pipelined
 * GET requests in one recv() (wrk sends 16 at a time ≈ 1.5–2 KB). */
#define CONN_BUF_SIZE (64 * 1024)
/* The upper bound a single request (headers + body) may reach before a 413 is
 * march_http_max_request() (HttpServer.max_request_bytes, default 32 MiB).
 * The per-connection buffer starts at CONN_BUF_SIZE and doubles on demand up
 * to that cap, so large request bodies (e.g. registry package tarball
 * uploads) are accepted instead of being rejected at the initial 64KB; a
 * request whose Content-Length already passes the cap is refused as soon as
 * its headers are in, before any of its body is buffered. */

/* macOS TCP_NOPUSH around pipelined batches is OFF. Darwin does not push
 * queued data when TCP_NOPUSH is cleared, so a batch smaller than one
 * segment can sit in the send queue with nothing in flight to trigger
 * output: measured, a 50-request pipelined burst's 7200 response bytes
 * stayed queued indefinitely once the socket became O_NONBLOCK for its
 * deadlines. The batch is already gathered into one iovec and sent with one
 * writev, so the cork bought nothing on macOS. Linux keeps TCP_CORK, whose
 * clearing does flush. */
#define MARCH_HTTP_POOL_NOPUSH 0

/* ── Deadline-aware socket I/O for connection_thread ─────────────────── */
/*
 * The pool and sequential servers time each connection by phase, like the
 * event loop (design: specs/2026-11-05-https-server-design.md, "Timeouts"):
 * idle (keep-alive, no request bytes), headers (from the request's first
 * byte), body and write (from the last progress). Every wait goes through
 * march_sched_wait_fd with an absolute deadline: on the sequential server's
 * green thread it parks, on a pool worker (an OS thread) it is a poll().
 * SO_RCVTIMEO is not used: preemption's SA_RESTART signals defeat it, and a
 * single receive timeout cannot express a deadline that does not move. The
 * socket is O_NONBLOCK while it serves HTTP (MSG_DONTWAIT alone is not
 * enough: Darwin's sendmsg blocks on a blocking socket regardless, measured)
 * and stays non-blocking for the WebSocket (march_ws_sock_new's send queue
 * sets O_NONBLOCK on every upgrade path), whose reads park in
 * march_sched_wait_fd with no timeout.
 */

/* 1 when fd is ready before deadline_ms (march_now_ms clock). */
static int conn_wait(int fd, int want_write, int64_t deadline_ms) {
    return march_sched_wait_fd(fd, want_write, deadline_ms) == MARCH_FDWAIT_READY;
}

/* writev the whole iovec, failing if progress_secs pass without a byte
 * accepted (a client that stopped reading). */
static int conn_writev(int fd, struct iovec *iov, int iovcnt) {
    int64_t step = (int64_t)g_march_https.progress_secs * 1000;
    int64_t deadline = march_now_ms() + step;
    while (iovcnt > 0) {
        ssize_t n = writev(fd, iov, iovcnt);     /* fd is O_NONBLOCK */
        if (n < 0) {
            int e = errno;
            if (e == EINTR) continue;
            if (e == EAGAIN || e == EWOULDBLOCK) {
                if (!conn_wait(fd, 1, deadline)) return -1;
                continue;
            }
            return -1;
        }
        deadline = march_now_ms() + step;
        while (n > 0 && iovcnt > 0) {
            if ((size_t)n >= iov->iov_len) {
                n -= (ssize_t)iov->iov_len;
                iov++;
                iovcnt--;
            } else {
                iov->iov_base = (char *)iov->iov_base + n;
                iov->iov_len -= (size_t)n;
                n = 0;
            }
        }
    }
    return 0;
}

/* ── HTTPS on the pool / sequential server ────────────────────────────── */
/*
 * A connection is its fd plus, for HTTPS, a march_tls_session_t driven by
 * this thread's own socket I/O: recv -> mts_feed -> mts_read for reads,
 * mts_write -> mts_take_out -> send for writes, every wait through conn_wait
 * with the same phase deadlines as plain HTTP (the handshake has its own).
 */
typedef struct { int fd; march_tls_session_t *tls; } pconn_t;

/* Send all of the session's pending ciphertext; -1 when progress_secs pass
 * without the socket taking a byte, or on a send error. */
static int tls_send_all(pconn_t *pc) {
    int64_t step = (int64_t)g_march_https.progress_secs * 1000;
    int64_t deadline = march_now_ms() + step;
    char    out[16384];
    size_t  off = 0, len = 0;
    for (;;) {
        if (off == len) {
            len = mts_take_out(pc->tls, out, sizeof out);
            off = 0;
            if (len == 0) return 0;
        }
        ssize_t n = send(pc->fd, out + off, len - off, 0);   /* fd is O_NONBLOCK */
        if (n < 0) {
            int e = errno;
            if (e == EINTR) continue;
            if (e == EAGAIN || e == EWOULDBLOCK) {
                if (!conn_wait(pc->fd, 1, deadline)) return -1;
                continue;
            }
            return -1;
        }
        off += (size_t)n;
        deadline = march_now_ms() + step;
    }
}

/* One non-waiting attempt to send what the session holds (the close_notify
 * on close: never worth a wait). */
static void tls_send_once(pconn_t *pc) {
    char out[16384];
    size_t len = mts_take_out(pc->tls, out, sizeof out);
    if (len > 0) (void)send(pc->fd, out, len, 0);
}

/* The TLS handshake, bounded by handshake_secs from now. 0 when done. */
static int tls_handshake(pconn_t *pc) {
    int64_t deadline = march_now_ms() + (int64_t)g_march_https.handshake_secs * 1000;
    for (;;) {
        mts_rc h = mts_handshake(pc->tls);
        if (mts_out_len(pc->tls) > 0 && tls_send_all(pc) != 0) return -1;
        if (h == MTS_DONE) return 0;
        if (h == MTS_FAIL) return -1;
        if (!conn_wait(pc->fd, 0, deadline)) return -1;
        char tmp[16384];
        ssize_t n = recv(pc->fd, tmp, sizeof tmp, 0);
        if (n == 0) return -1;
        if (n < 0) {
            int e = errno;
            if (e == EINTR || e == EAGAIN || e == EWOULDBLOCK) continue;
            return -1;
        }
        if (mts_feed(pc->tls, tmp, (size_t)n) != 0) return -1;
    }
}

/* Read up to cap plaintext bytes without waiting: > 0 bytes, 0 at EOF, -1
 * with errno (EAGAIN: wait for the socket and call again). */
static ssize_t pconn_recv(pconn_t *pc, void *buf, size_t cap) {
    if (!pc->tls) return recv(pc->fd, buf, cap, 0);
    for (;;) {
        size_t k = 0;
        mts_rc r = mts_read(pc->tls, buf, cap, &k);
        if (k > 0) {
            /* A read can leave session output (a TLS 1.3 key update). */
            if (mts_out_len(pc->tls) > 0 && tls_send_all(pc) != 0) { errno = EPIPE; return -1; }
            return (ssize_t)k;
        }
        if (r == MTS_EOF) return 0;
        if (r == MTS_FAIL) { errno = EPROTO; return -1; }
        char tmp[16384];
        ssize_t n = recv(pc->fd, tmp, sizeof tmp, 0);
        if (n <= 0) return n;
        if (mts_feed(pc->tls, tmp, (size_t)n) != 0) { errno = ENOMEM; return -1; }
    }
}

/* Write a whole response batch: plaintext connections writev it, HTTPS ones
 * encrypt it and send the ciphertext. */
static int pconn_writev(pconn_t *pc, struct iovec *iov, int iovcnt) {
    if (!pc->tls) return conn_writev(pc->fd, iov, iovcnt);
    for (int i = 0; i < iovcnt; i++)
        if (iov[i].iov_len && mts_write(pc->tls, iov[i].iov_base, iov[i].iov_len) != 0)
            return -1;
    return tls_send_all(pc);
}

int march_http_write_iov(int fd, march_tls_session_t *tls,
                         struct iovec *iov, int iovcnt) {
    pconn_t conn = { fd, tls };
    return pconn_writev(&conn, iov, iovcnt);
}

void march_http_snapshot_scratch(struct iovec *iov, int n, char *snapshot,
                                 size_t used) {
    char *scratch = march_response_tls_scratch();
    memcpy(snapshot, scratch, used);
    for (int i = 0; i < n; i++) {
        uintptr_t offset = (uintptr_t)iov[i].iov_base - (uintptr_t)scratch;
        if (offset < used) iov[i].iov_base = snapshot + offset;
    }
}

static void response_cork(int fd, int value) {
#if defined(__APPLE__) && defined(TCP_NOPUSH) && MARCH_HTTP_POOL_NOPUSH
    setsockopt(fd, IPPROTO_TCP, TCP_NOPUSH, &value, sizeof(value));
#elif defined(__linux__) && defined(TCP_CORK)
    setsockopt(fd, IPPROTO_TCP, TCP_CORK, &value, sizeof(value));
#else
    (void)fd;
    (void)value;
#endif
}

typedef struct {
    pconn_t *pc;
    int *corked;
    struct iovec *iov;
    int *n;
    march_response_t *response;
    void **done_conns;
    int *done_n;
} pool_hints_batch_t;

static int pool_flush_for_hints(void *arg) {
    pool_hints_batch_t *b = arg;
    if (*b->corked) {
        response_cork(b->pc->fd, 0);
        *b->corked = 0;
    }
    if (*b->n == 0) return 0;
    int result = pconn_writev(b->pc, b->iov, *b->n);
    *b->n = 0;
    b->response->scratch_used = 0;
    march_http_release_conns(b->done_conns, b->done_n);
    return result;
}

/* Answer an oversized request with 413 (plain or TLS) and stop writing; the
 * caller closes without reading the rest of the body. */
static void pconn_send_413(pconn_t *pc) {
    struct iovec v = { (void *)march_http_413_response, march_http_413_response_len };
    (void)pconn_writev(pc, &v, 1);
    if (!pc->tls) shutdown(pc->fd, SHUT_WR);
}

/* Answer a request the parser refused with 400 (or 501), then stop. */
static void pconn_send_reject(pconn_t *pc, int parse_result) {
    size_t      len  = 0;
    const char *resp = march_http_reject_response(parse_result, &len);
    struct iovec v = { (void *)resp, len };
    (void)pconn_writev(pc, &v, 1);
    if (!pc->tls) shutdown(pc->fd, SHUT_WR);
}

/* The thread-pool server's one extra listener (march_http_server_listen
 * refuses any other set-up before it starts): its pipeline, or NULL. */
static void *pool_plain_pipeline(void) {
    return g_march_https.nlisteners == 1 ? g_march_https.listeners[0].pipeline : NULL;
}

/* Each connection worker: keep-alive loop with HTTP pipelining support.
 * Reads into a persistent buffer, parses up to PIPELINE_BATCH requests
 * per recv(), batches all response iovecs into a single writev() call,
 * and carries leftover bytes forward for the next parse cycle. */
static void *connection_thread(void *arg) {
    conn_thread_arg_t *a = (conn_thread_arg_t *)arg;
    int fd = a->client_fd;
    void *pipeline = a->pipeline;
    int is_tls = a->is_tls;
    free(a);

    /* This pool worker is a non-scheduler OS thread that runs compiled March
     * code; force atomic "local" refcounts so concurrent workers don't race
     * shared closures/constants (see march_rc_set_thread_concurrent). */
    march_rc_set_thread_concurrent(1);

    /* Disable Nagle — we send complete responses with writev(). */
#if defined(IPPROTO_TCP) && defined(TCP_NODELAY)
    {
        int one = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    }
#endif

    /* Increase send buffer to absorb batched multi-response writes. */
#if defined(SOL_SOCKET) && defined(SO_SNDBUF)
    {
        int bufsz = 128 * 1024;
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufsz, sizeof(bufsz));
    }
#endif

    /* Phase clocks (march_now_ms): when the connection last went idle,
     * when the buffered request's first byte arrived, the last read that
     * brought bytes; and whether that request's headers are known complete
     * (so a large body is not rescanned on every read). */
    int64_t t_idle = march_now_ms(), t_first = 0, t_last = 0;
    int     headers_done = 0;
    march_set_nonblocking(fd);

    /* Closure apply fn — extracted once. */
    char        *clo = (char *)pipeline;
    closure_fn_t fn  = *(closure_fn_t *)(clo + 16);

    /* The sequential server runs this worker on a green thread. Drain each
     * final response before the next handler can park and resume on a
     * different OS thread with a different response scratch buffer. */
    const int request_batch = march_sched_current() ? 1 : PIPELINE_BATCH;

    /* Persistent per-connection read buffer.  Starts at CONN_BUF_SIZE and grows
       on demand (see the recv step below) up to max_req. */
    const size_t max_req = march_http_max_request();
    size_t buf_cap = CONN_BUF_SIZE;
    char  *buf     = malloc(buf_cap);
    size_t buf_len = 0;   /* valid bytes in buf */

    if (!buf) { close(fd); return NULL; }

    /* The Socket in every Conn this connection builds. */
    struct sockaddr_storage peer = {0};     /* AF_UNSPEC if the call fails */
    socklen_t peer_len = sizeof peer;
    (void)getpeername(fd, (struct sockaddr *)&peer, &peer_len);
    void *sock = march_http_conn_sock(fd, (const struct sockaddr *)&peer, is_tls, MARCH_HTTP_V1);

    /* HTTPS: a session on the current certificate, registered by fd for
     * WebSocket I/O, then the handshake. */
    pconn_t pc = { fd, NULL };
    int     running = 1;
    int     ws_handed = 0;        /* the TLS session went to a WebSocket handler */
    int     ws_spawned = 0;       /* fd and session went to a green WebSocket handler */
    if (is_tls) {
        pc.tls = mts_new_from_slot();
        if (!pc.tls) {
            running = 0;
        } else {
            mts_registry_put(fd, pc.tls);
            if (tls_handshake(&pc) != 0) running = 0;
            t_idle = march_now_ms();
        }
    }

    /* ── Keep-alive / pipelined request loop ──────────────────────── */
    while (running) {

        /* 1. Try to parse pipelined requests already in the buffer. */
        while (buf_len > 0) {
            march_http_request_t reqs[PIPELINE_BATCH];
            size_t consumed = 0;
            int n = march_http_parse_pipelined(buf, buf_len,
                                                reqs, request_batch,
                                                &consumed);
            if (n < 0) {        /* the request at the front is invalid */
                pconn_send_reject(&pc, n);
                running = 0;
                break;
            }
            if (n == 0) break;  /* incomplete or empty — need more data */

            /* 2. Process all parsed requests, batching responses.
             *
             * A single march_response_t is reused across the batch:
             *   - iov_count is reset to 0 for each new response.
             *   - scratch_used carries forward so every response occupies
             *     a non-overlapping slice of the TLS scratch buffer.
             * All iovecs are accumulated in batch_iov[], then sent with
             * one writev() syscall.  TCP_NOPUSH / TCP_CORK hold the kernel
             * from flushing partial segments during accumulation.
             *
             * Corking only earns its two setsockopt() syscalls when the batch
             * can emit more than one writev() — i.e. when this parse yielded
             * several pipelined requests.  A single request is sent by exactly
             * one writev(), which the kernel already coalesces, so for n == 1
             * the cork/uncork pair is pure overhead.  Measured on macOS/arm64
             * (wrk -t4 -c100, examples/http_hello): the pair cost ~1.5 us of
             * the ~32 us total CPU per request, ~5%.  Non-pipelining clients —
             * browsers, curl, and wrk — take the n == 1 path for every single
             * request, so this is the common case, not a corner case. */
            {
                struct iovec  batch_iov[CONN_BATCH_IOV_MAX];
                int           batch_n = 0;
                /* Results whose iovecs are in batch_iov; released right
                 * after the writev that drains them. */
                void         *done_conns[PIPELINE_BATCH];
                int           done_n  = 0;
                int           corked = (n > 1);
                march_response_t bresp;
                bresp.iov_count    = 0;
                bresp.scratch_used = 0;
                pool_hints_batch_t hints_batch = {
                    &pc, &corked, batch_iov, &batch_n, &bresp, done_conns, &done_n
                };
                if (corked) response_cork(fd, 1);

                for (int i = 0; i < n && running; i++) {
                    /* Once a stop is requested every response says `Connection: close`,
                     * so a client that keeps sending requests on this connection
                     * is told to go away instead of holding the stop open. */
                    int   keep_alive  = march_detect_keep_alive_simd(&reqs[i])
                        && !atomic_load_explicit(&g_http_shutdown,
                                                 memory_order_relaxed);
                    int   head_only   = march_http_request_is_head(&reqs[i]);
                    void *conn        = march_conn_from_parsed(&reqs[i],
                                                                buf, buf_len, sock);
                    /* One fresh closure reference per call — the apply-fn
                     * consumes it (see march_process_one_request). */
                    march_incrc_local(pipeline);
                    march_http_hints_t hints = {
                        .sock = sock, .fd = fd, .tls = pc.tls,
                        .flush = pool_flush_for_hints, .flush_arg = &hints_batch
                    };
                    void *result_conn = march_http_call_request(fn, pipeline, conn,
                        reqs[i].minor_version ? &hints : NULL);

                    if (hints.failed) {
                        if (result_conn) march_http_release_conn(result_conn);
                        running = 0;
                        break;
                    }

                    if (!result_conn) {
                        if (batch_n > 0) {
                            pconn_writev(&pc, batch_iov, batch_n);
                            batch_n = 0;
                        }
                        march_http_release_conns(done_conns, &done_n);
                        if (!pc.tls)
                            march_http_send_handler_error(fd, head_only);
                        running = 0;
                        break;
                    }

                    /* WebSocket upgrade check. */
                    char    *rc_p        = (char *)result_conn;
                    void    *upgrade_val = *(void **)(rc_p + 112);
                    int32_t  upgrade_tag =
                        *(int32_t *)((char *)upgrade_val + 8);
                    if (upgrade_tag == 1) {
                        /* Flush pending batch before handing off to WS. */
                        if (batch_n > 0) {
                            pconn_writev(&pc, batch_iov, batch_n);
                            batch_n = 0;
                        }
                        if (corked) { response_cork(fd, 0); corked = 0; }
                        void *ws_closure =
                            *(void **)((char *)upgrade_val + 16);
                        void *ws_key =
                            find_ws_key_header(*(void **)(rc_p + 56));
                        if (ws_key) {
                            march_string *wk = (march_string *)ws_key;
                            if (wk->len <= 0 || wk->len > 256) ws_key = NULL;
                        }
                        if (!ws_key) {
                            /* Not a WebSocket handshake (a plain GET to the
                             * socket's route): 400 and close, RFC 6455 4.2.1. */
                            pconn_send_reject(&pc, MARCH_HTTP_PARSE_BAD);
                        } else if (!march_ws_os_threads()) {
                            /* Hand the connection to a green-thread handler
                             * (march_ws_spawn_handler) and give this worker
                             * back to the pool: the handler owns the fd (kept
                             * non-blocking; it parks on it) and the TLS
                             * session, sends the 101 and closes both. */
                            march_string *k = (march_string *)ws_key;
                            char *key = (k->len > 0 && k->len <= 256)
                                        ? malloc((size_t)k->len) : NULL;
                            if (key) {
                                memcpy(key, k->data, (size_t)k->len);
                                if (pc.tls) mts_ws_begin(pc.tls);
                                /* The handler consumes one closure reference;
                                 * the result's `upgrade` still owns another. */
                                march_incrc(ws_closure);
                                if (march_ws_spawn_handler(fd, pc.tls, ws_closure,
                                                           key, (size_t)k->len) == 0) {
                                    ws_spawned = 1;
                                } else {
                                    free(key);
                                    march_decrc(ws_closure);
                                    if (pc.tls) ws_handed = 1;   /* torn down below */
                                }
                            }
                        } else {
                            /* MARCH_WS_OS_THREADS=1: the handler runs right
                               here, on this worker.  Cleared to blocking here,
                               but march_ws_sock_new (ws_sendq_new) makes the
                               fd non-blocking again for ws:// and wss:// alike:
                               reads and writes use MSG_DONTWAIT and wait in
                               march_sched_wait_fd (a plain poll() off the
                               scheduler), with no receive timeout (the
                               deadlines above are waits, not socket options),
                               so an idle WebSocket's reads wait until the peer
                               sends or closes. */
                            int fl = fcntl(fd, F_GETFL, 0);
                            if (fl >= 0) fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
                            /* wss://: the WsSocket names its session (see
                             * march_ws_sock_value). */
                            if (pc.tls) { mts_ws_begin(pc.tls); ws_handed = 1; }
                            int64_t ws_v = march_ws_sock_value(fd, pc.tls);
                            march_ws_handshake(ws_v, ws_key);
                            void *ws_box;
                            void *ws_sock = march_ws_sock_new(ws_v, &ws_box);
                            /* The call consumes one closure reference; the
                             * result's `upgrade` still owns another. */
                            march_incrc(ws_closure);
                            call_closure1(ws_closure, ws_sock);
                            march_ws_sock_done(ws_box);
                        }
                        /* Earlier results of this batch were drained by the
                         * writev_all above; this one is done with too. */
                        march_http_release_conns(done_conns, &done_n);
                        march_http_release_conn(result_conn);
                        running = 0;
                        break;
                    }

                    /* Build response, carrying scratch_used forward. */
                    int64_t resp_status  = *(int64_t *)(rc_p + 72);
                    void   *resp_headers = *(void **)(rc_p + 80);
                    void   *resp_body    = *(void **)(rc_p + 88);
                    if (resp_status == 0) resp_status = 200;

                    march_populate_response_ka(&bresp, resp_status,
                                                resp_headers, resp_body,
                                                keep_alive, head_only, NULL);

                    /* If this response would overflow the batch, flush and
                     * restart.  In normal operation (≤16 headers/response)
                     * this never triggers; it guards against pathological
                     * responses with many headers. */
                    if (batch_n + bresp.iov_count > CONN_BATCH_IOV_MAX) {
                        pconn_writev(&pc, batch_iov, batch_n);
                        batch_n            = 0;
                        march_http_release_conns(done_conns, &done_n);
                        bresp.scratch_used = 0;
                        march_populate_response_ka(&bresp, resp_status,
                                                    resp_headers, resp_body,
                                                    keep_alive, head_only, NULL);
                    }

                    memcpy(batch_iov + batch_n, bresp.iov,
                           (size_t)bresp.iov_count * sizeof(struct iovec));
                    batch_n += bresp.iov_count;
                    done_conns[done_n++] = result_conn;

                    if (!keep_alive) { running = 0; break; }
                }

                /* Single writev() for the entire batch. */
                if (batch_n > 0) pconn_writev(&pc, batch_iov, batch_n);
                march_http_release_conns(done_conns, &done_n);

                /* Release TCP_NOPUSH / TCP_CORK → kernel flushes.  Not
                 * after a WebSocket handoff (ws_spawned): the upgrade
                 * released it already, and the fd is the handler's now --
                 * it may have closed it, and the number may belong to
                 * another connection. */
                if (corked && !ws_spawned) response_cork(fd, 0);
            }

            /* 3. Shift unconsumed bytes to the front. */
            if (consumed > 0 && consumed < buf_len) {
                memmove(buf, buf + consumed, buf_len - consumed);
                buf_len -= consumed;
            } else if (consumed >= buf_len) {
                buf_len = 0;
            }
            /* Requests went out: the next one's clocks start fresh. */
            headers_done = 0;
            t_idle = t_first = t_last = march_now_ms();

            if (!running) break;
        }

        if (!running) break;

        /* Drop a buffer grown for a large request once it is consumed, so an
         * idle keep-alive connection holds CONN_BUF_SIZE, not its largest
         * upload. */
        if (buf_len == 0 && buf_cap > CONN_BUF_SIZE) {
            char *nbuf = realloc(buf, CONN_BUF_SIZE);
            if (nbuf) { buf = nbuf; buf_cap = CONN_BUF_SIZE; }
        }

        /* The request at the front of the buffer is incomplete (the loop
         * above served every complete one). Refuse it once it can never fit
         * max_req: when its headers arrive with a Content-Length past the
         * cap (before its body is read), or when it holds max_req bytes and
         * is still incomplete (a request with no Content-Length). */
        if (buf_len > 0 && !headers_done) {
            headers_done = march_http_has_header_end(buf, buf_len);
            if (headers_done && march_http_request_over_cap(buf, buf_len, max_req)) {
                pconn_send_413(&pc);
                break;
            }
        }
        if (buf_len > 0 && buf_len >= max_req) {   /* incomplete, so it needs more */
            pconn_send_413(&pc);
            break;
        }

        /* 4. Read more data from the socket. */
        size_t space = buf_cap - buf_len;
        if (space == 0) {
            /* Buffer full with no complete request yet — grow it (doubling) up
               to max_req before giving up, so large request bodies (e.g.
               registry tarball uploads) are accepted rather than 413'd at the
               initial 64KB.  Only a request that exceeds the cap gets a 413. */
            if (buf_cap >= max_req) {
                pconn_send_413(&pc);
                break;
            }
            size_t new_cap = buf_cap * 2;
            if (new_cap > max_req) new_cap = max_req;
            char *nbuf = realloc(buf, new_cap);
            if (!nbuf) {
                pconn_send_413(&pc);
                break;
            }
            buf     = nbuf;
            buf_cap = new_cap;
            space   = buf_cap - buf_len;
        }
        /* Wait for bytes until this phase's deadline (headers_done is
           current: the size check above just updated it). */
        int64_t deadline;
        if (buf_len == 0)
            deadline = t_idle + (int64_t)g_march_https.idle_secs * 1000;
        else if (headers_done)
            deadline = t_last + (int64_t)g_march_https.progress_secs * 1000;
        else
            deadline = t_first + (int64_t)g_march_https.header_secs * 1000;
        /* Mid-request, read first and wait only when there is nothing, so
         * pipelined or already-readable bytes cost no poll and a TLS
         * session's buffered plaintext (which raises no readiness) is read
         * at once. On an idle keep-alive connection the next request has
         * usually not arrived yet, so wait first: one poll and one recv
         * rather than recv, EAGAIN, poll, recv. The deadline is checked on
         * every pass, so bytes that keep trickling in do not extend a header
         * or body deadline. */
        if (march_now_ms() >= deadline) break;
        if (buf_len == 0 && !(pc.tls && mts_has_input(pc.tls))) {
            /* Idle between requests.  Wait in short slices rather than one
             * wait to the idle deadline: a stop (SIGTERM) joins every worker,
             * and a worker parked here for up to idle_secs -- or, for a client
             * whose requests keep resetting the clock, indefinitely -- held
             * the whole process open until SIGKILL.  A request that is already
             * readable is still served (and answered `Connection: close`). */
            int ready = 0;
            for (;;) {
                int64_t now   = march_now_ms();
                int64_t slice = now + 250;
                if (slice > deadline) slice = deadline;
                if (conn_wait(fd, 0, slice)) { ready = 1; break; }
                if (atomic_load_explicit(&g_http_shutdown, memory_order_relaxed)
                    || march_now_ms() >= deadline)
                    break;
            }
            if (!ready) break;                    /* idle deadline, or stopping */
        }
        ssize_t n = pconn_recv(&pc, buf + buf_len, space);
        if (n < 0) {
            int e = errno;
            if (e == EINTR) continue;
            if (e == EAGAIN || e == EWOULDBLOCK) {
                if (!conn_wait(fd, 0, deadline)) break;   /* deadline passed */
                continue;
            }
            break;
        }
        if (n == 0) break;  /* EOF */
        int64_t now = march_now_ms();
        if (buf_len == 0) t_first = now;
        t_last = now;
        buf_len += (size_t)n;
    }

    free(buf);
    if (ws_spawned) {
        /* The handler owns the fd and the session now: no close here. */
        march_http_conn_sock_handoff(sock);
        return NULL;
    }
    march_http_conn_sock_done(sock);
    if (ws_handed) {
        march_ws_tls_teardown(fd, pc.tls);   /* waits out other tasks' sends */
        return NULL;
    }
    if (pc.tls) {
        /* Forget the session before the fd number can be reused. */
        mts_shutdown(pc.tls);
        tls_send_once(&pc);
        mts_registry_take(fd);
        mts_free(pc.tls);
    }
    close(fd);
    return NULL;
}

/* ── Thread pool ──────────────────────────────────────────────────────── */

/* Ring-buffer capacity for pending connection fds.  Must be a power of 2.
 * At 4096 slots the accept loop can absorb burst traffic without blocking. */
#define MARCH_HTTP_QUEUE_CAPACITY 4096

typedef struct {
    int             fds[MARCH_HTTP_QUEUE_CAPACITY];
    unsigned char   plain[MARCH_HTTP_QUEUE_CAPACITY];  /* 1: accepted on the plain listener */
    size_t          head;       /* next slot to consume */
    size_t          tail;       /* next slot to produce into */
    size_t          count;      /* current occupancy */
    pthread_mutex_t lock;
    pthread_cond_t  not_empty;  /* signalled when count goes 0→1 */
    pthread_cond_t  not_full;   /* signalled when count drops below capacity */
} http_work_queue_t;

/* The pool is ELASTIC, and it has to be.  A worker owns a connection for that
 * connection's entire keep-alive lifetime (connection_thread loops until EOF
 * or idle timeout), so with a fixed worker count N the server serves at most N
 * concurrent connections — every further connection is accepted by the kernel,
 * shows the client a successful connect, and is then never read.  Measured
 * before this was elastic: at 256 offered connections, 28 workers served 28
 * and 228 sat with unread bytes in Recv-Q indefinitely.
 *
 * So `size` is a floor (warm workers), not a ceiling.  A worker about to park
 * on a connection grows the pool if it was the last idle one, up to
 * `max_size`.  `threads` is allocated at max_size upfront so growth never
 * reallocates a live array and shutdown can still join every worker. */
typedef struct {
    pthread_t        *threads;
    int               size;       /* worker threads started so far */
    int               max_size;   /* hard ceiling on worker threads */
    _Atomic int       busy;       /* workers currently inside connection_thread */
    void             *pipeline;   /* shared March pipeline closure */
    http_work_queue_t queue;
    _Atomic int       shutdown;   /* set to 1 to request worker exit */
} http_pool_t;

static http_pool_t g_pool;
/* Strong definition of the graceful-shutdown flag (also used by
 * march_http_evloop.c and, via a weak fallback, march_runtime.c — which needs
 * the symbol in the REPL/JIT runtime-only build where march_http.c is absent).
 * This strong def overrides that weak one whenever both are linked. */
_Atomic int g_http_shutdown = 0;  /* set by signal handlers to request shutdown */

static void http_signal_handler(int sig) {
    (void)sig;
    atomic_store_explicit(&g_http_shutdown, 1, memory_order_relaxed);
}

static void *pool_worker(void *arg);

/* Called by a worker that has just taken a connection and is about to park on
 * it for the connection's lifetime.  If that leaves no idle worker, start one
 * more so the next arrival is served rather than queued behind a keep-alive
 * loop.  Caller must NOT hold the queue lock.
 *
 * Grows by one per starved dequeue rather than in blocks: connections arrive
 * one at a time, so one-at-a-time growth tracks demand exactly and a burst
 * that closes again leaves the pool only as large as its peak concurrency. */
static void pool_grow_if_starved(void) {
    pthread_mutex_lock(&g_pool.queue.lock);
    /* The shutdown test MUST be inside the lock, and must be re-read here
       rather than cached from before it.  march_http_pool_stop sets shutdown,
       then takes this lock and snapshots `size` as the set of threads it will
       join.  A grow that checked shutdown before the lock could observe 0,
       block until stop released the lock, and then create thread `size` —
       after the snapshot.  That worker is never joined, and stop goes on to
       destroy the very mutex and condvar it is about to wait on. */
    if (atomic_load_explicit(&g_pool.shutdown, memory_order_acquire)) {
        pthread_mutex_unlock(&g_pool.queue.lock);
        return;
    }
    int busy = atomic_load_explicit(&g_pool.busy, memory_order_relaxed);
    if (busy >= g_pool.size && g_pool.size < g_pool.max_size) {
        int idx = g_pool.size;
        if (pthread_create(&g_pool.threads[idx], NULL, pool_worker, NULL) == 0) {
            g_pool.size = idx + 1;
        } else {
            /* Out of threads: the connection still gets served by this worker.
               Report once per failure — a silent cap is what made the fixed
               pool's starvation invisible in the first place. */
            fprintf(stderr, "march: pool grow to %d failed: %s "
                            "(serving %d connections)\n",
                    idx + 1, strerror(errno), busy);
        }
    }
    pthread_mutex_unlock(&g_pool.queue.lock);
}

/* Worker thread: dequeue fds and run the connection handler in a loop. */
static void *pool_worker(void *arg) {
    (void)arg;
    for (;;) {
        pthread_mutex_lock(&g_pool.queue.lock);
        while (g_pool.queue.count == 0 &&
               !atomic_load_explicit(&g_pool.shutdown, memory_order_relaxed)) {
            pthread_cond_wait(&g_pool.queue.not_empty, &g_pool.queue.lock);
        }
        if (g_pool.queue.count == 0) {
            /* Shutdown requested and queue is drained — exit. */
            pthread_mutex_unlock(&g_pool.queue.lock);
            break;
        }
        int fd = g_pool.queue.fds[g_pool.queue.head];
        int on_plain = g_pool.queue.plain[g_pool.queue.head];
        g_pool.queue.head = (g_pool.queue.head + 1) % MARCH_HTTP_QUEUE_CAPACITY;
        g_pool.queue.count--;
        pthread_cond_signal(&g_pool.queue.not_full);
        pthread_mutex_unlock(&g_pool.queue.lock);

        conn_thread_arg_t *a = malloc(sizeof(conn_thread_arg_t));
        if (a) {
            a->client_fd = fd;
            a->pipeline  = on_plain ? pool_plain_pipeline() : g_pool.pipeline;
            a->is_tls    = on_plain ? 0 : g_march_https.tls;
            /* Count this worker busy BEFORE growing, so the grow check sees
               it occupied; connection_thread does not return until the
               connection closes or times out. */
            atomic_fetch_add_explicit(&g_pool.busy, 1, memory_order_relaxed);
            pool_grow_if_starved();
            connection_thread(a);   /* handles fd and frees a */
            atomic_fetch_sub_explicit(&g_pool.busy, 1, memory_order_relaxed);
        } else {
            close(fd);
        }
    }
    return NULL;
}

/* Start the pool's initial g_pool.size workers.  Runs on the scheduler's
   NATIVE stack (march_sched_run_on_sched_stack): march_http_server_listen,
   the caller, is a green thread, and under ASAN pthread_create runs with
   every signal blocked, so a lazy green-stack growth fault inside it is fatal
   (silent exit 139; see march_sched_getaddrinfo's resolver spawn in
   march_scheduler.c).  pool_grow_if_starved needs no such care: it runs on a
   pool worker, an ordinary OS thread. */
static void pool_spawn_initial(void *arg) {
    (void)arg;
    for (int i = 0; i < g_pool.size; i++) {
        if (pthread_create(&g_pool.threads[i], NULL, pool_worker, NULL) != 0) {
            fprintf(stderr, "march: pool worker[%d] create failed: %s\n",
                    i, strerror(errno));
            g_pool.size = i;   /* only join threads we actually started */
            break;
        }
    }
}

void march_http_pool_start(int64_t pool_size, void *pipeline) {
    march_http_pool_start_max(pool_size, 0, pipeline);
}

void march_http_pool_start_max(int64_t pool_size, int64_t max_conns,
                                void *pipeline) {
    if (pool_size <= 0) {
        /* Auto-detect: 2× logical CPUs, clamped to [4, 256]. */
        long ncpus = sysconf(_SC_NPROCESSORS_ONLN);
        pool_size  = (ncpus > 0) ? ncpus * 2 : MARCH_HTTP_POOL_DEFAULT_SIZE;
        if (pool_size < 4)   pool_size = 4;
        if (pool_size > 256) pool_size = 256;
    }

    /* Ceiling on concurrent connections.  This is what HttpServer's
       max_connections has always meant and never enforced — it was accepted
       and discarded (`(void)max_conns`), which is part of why the fixed pool's
       real limit was invisible.  A connection beyond the ceiling still waits
       for a worker, but the ceiling is now an explicit, documented number
       rather than an accident of CPU count. */
    int64_t max_size = (max_conns > 0) ? max_conns : MARCH_HTTP_POOL_MAX_SIZE;
    if (max_size < pool_size) max_size = pool_size;
    if (max_size > MARCH_HTTP_POOL_HARD_MAX) max_size = MARCH_HTTP_POOL_HARD_MAX;

    memset(&g_pool, 0, sizeof(g_pool));
    g_pool.size     = (int)pool_size;
    g_pool.max_size = (int)max_size;
    g_pool.pipeline = pipeline;
    atomic_store_explicit(&g_pool.shutdown, 0, memory_order_relaxed);
    atomic_store_explicit(&g_pool.busy, 0, memory_order_relaxed);

    pthread_mutex_init(&g_pool.queue.lock, NULL);
    pthread_cond_init(&g_pool.queue.not_empty, NULL);
    pthread_cond_init(&g_pool.queue.not_full, NULL);

    /* Sized for max_size, not pool_size: pool_grow_if_starved() writes into
       slots past the initial run while other workers are live, so this array
       must never be reallocated after the workers start. */
    g_pool.threads = malloc(sizeof(pthread_t) * (size_t)g_pool.max_size);
    if (!g_pool.threads) {
        fprintf(stderr, "march: thread pool alloc failed\n");
        g_pool.size = 0;
        return;
    }

    march_sched_run_on_sched_stack(pool_spawn_initial, NULL);
    fprintf(stderr, "march: HTTP thread pool started "
                    "(%d workers, growing to %d as connections arrive)\n",
            g_pool.size, g_pool.max_size);
}

void march_http_pool_stop(void) {
    /* Signal workers to exit once the queue drains. */
    atomic_store_explicit(&g_pool.shutdown, 1, memory_order_release);
    /* Read `size` under the lock and join that snapshot.  pool_grow_if_starved
       both reads shutdown and mutates size under this same lock, and it bails
       when shutdown is set — so once we have released the lock below, no
       worker beyond `n` can be created and the snapshot is complete. */
    pthread_mutex_lock(&g_pool.queue.lock);
    int n = g_pool.size;
    pthread_cond_broadcast(&g_pool.queue.not_empty);
    pthread_mutex_unlock(&g_pool.queue.lock);

    for (int i = 0; i < n; i++)
        pthread_join(g_pool.threads[i], NULL);

    free(g_pool.threads);
    g_pool.threads = NULL;

    pthread_mutex_destroy(&g_pool.queue.lock);
    pthread_cond_destroy(&g_pool.queue.not_empty);
    pthread_cond_destroy(&g_pool.queue.not_full);

    fprintf(stderr, "march: HTTP thread pool stopped\n");
}

/* Event-loop selection, resolved once per process.
 *
 * Both servers are linked into every binary, so this is a runtime choice.  It
 * used to be a compile-time #if, which meant switching implementations
 * required recompiling the user's program — and left the faster server
 * unreachable in every shipped binary unless someone happened to know the
 * build-time variable.
 *
 * -DMARCH_HTTP_USE_EVLOOP still forces it on unconditionally, so existing
 * build recipes keep working. */
int march_http_evloop_enabled(void) {
#if defined(MARCH_HTTP_USE_EVLOOP)
    return 1;                      /* build-time force-on */
#elif defined(MARCH_HTTP_USE_BLOCKING)
    return 0;                      /* build-time force-off */
#else
    /* DEFAULT: the event loop.  Measured on idle 4-vCPU Linux/epoll, wrk
     * -c256, one binary switching at runtime: 76-80k req/s at 25-27
     * CPU-us/request against the pool's 46-51k at 43-47 — +61% throughput,
     * -42% CPU per request.
     *
     * The cost of this default is real and worth stating plainly: event-loop
     * threads MUST NOT BLOCK.  A handler doing synchronous I/O — the classic
     * case is a blocking database call — stalls every other connection
     * assigned to that loop thread.  An application whose handlers block
     * should set MARCH_HTTP_EVLOOP=0 and get the thread pool back, where each
     * connection has its own OS thread and blocking is free.
     *
     * Explicit "0"/"false"/"no" opts out; anything else (including unset)
     * takes the event loop. */
    static int cached = -1;
    if (cached >= 0) return cached;
    const char *v = getenv("MARCH_HTTP_EVLOOP");
    cached = (v && (strcmp(v, "0") == 0 ||
                    strcmp(v, "false") == 0 ||
                    strcmp(v, "no") == 0)) ? 0 : 1;
    return cached;
#endif
}

/* The thread-pool server's accept loop (march_http_server_listen). */
typedef struct {
    int64_t port;
    int64_t listen_fd;   /* -1 until bound in bootstrap mode (tls_wait_for_cert) */
    int64_t plain_fd;
    void   *pipeline;
    int     sequential;
} accept_ctx;

static void accept_loop(accept_ctx *c) {
    while (!atomic_load_explicit(&g_http_shutdown, memory_order_relaxed)) {
        if (c->listen_fd < 0 && !march_https_awaiting_cert()) {
            c->listen_fd = tcp_listen_raw(c->port);
            if (c->listen_fd < 0) {
                fprintf(stderr, "march_http_server_listen: tcp_listen(%lld) failed: %s\n",
                        (long long)c->port, strerror(errno));
                break;
            }
            fprintf(stderr, "march: https: certificate installed; HTTPS listening on port %lld\n",
                    (long long)c->port);
            march_http_signal_ready();
        }
        fd_set rfds;
        FD_ZERO(&rfds);
        if (c->listen_fd >= 0) FD_SET((int)c->listen_fd, &rfds);
        if (c->plain_fd >= 0) FD_SET((int)c->plain_fd, &rfds);
        int maxfd = (int)(c->plain_fd > c->listen_fd ? c->plain_fd : c->listen_fd);
        struct timeval tv = {.tv_sec = 1, .tv_usec = 0};
        int r = select(maxfd + 1, &rfds, NULL, NULL, &tv);
        /* march_errno_now(): tcp_accept_raw below parks, so on a later
         * iteration of this loop a direct `errno` can be the errno of the
         * scheduler thread this green thread left (march_scheduler.h). */
        if (r < 0) {
            if (march_errno_now() == EINTR) continue;
            break;
        }
        if (r == 0) continue;   /* timeout — check g_http_shutdown and loop */

        int on_plain = c->plain_fd >= 0 && FD_ISSET((int)c->plain_fd, &rfds)
                       && !(c->listen_fd >= 0 && FD_ISSET((int)c->listen_fd, &rfds));
        int64_t client_fd = tcp_accept_raw(on_plain ? c->plain_fd : c->listen_fd);
        if (client_fd < 0) continue;

        if (c->sequential) {
            /* Handle inline on this (scheduler green-thread) accept loop. */
            conn_thread_arg_t *a = malloc(sizeof(conn_thread_arg_t));
            if (!a) { close((int)client_fd); continue; }
            a->client_fd = (int)client_fd;
            a->pipeline  = on_plain ? pool_plain_pipeline() : c->pipeline;
            a->is_tls    = on_plain ? 0 : g_march_https.tls;
            connection_thread(a);   /* handles fd and frees a */
            continue;
        }

        /* Pool path: enqueue the accepted fd for a worker.
         * Block if the queue is full rather than dropping the connection. */
        pthread_mutex_lock(&g_pool.queue.lock);
        while (g_pool.queue.count == MARCH_HTTP_QUEUE_CAPACITY &&
               !atomic_load_explicit(&g_http_shutdown, memory_order_relaxed)) {
            pthread_cond_wait(&g_pool.queue.not_full, &g_pool.queue.lock);
        }
        if (!atomic_load_explicit(&g_http_shutdown, memory_order_relaxed)) {
            g_pool.queue.fds[g_pool.queue.tail] = (int)client_fd;
            g_pool.queue.plain[g_pool.queue.tail] = (unsigned char)on_plain;
            g_pool.queue.tail = (g_pool.queue.tail + 1) % MARCH_HTTP_QUEUE_CAPACITY;
            g_pool.queue.count++;
            pthread_cond_signal(&g_pool.queue.not_empty);
        } else {
            close((int)client_fd);
        }
        pthread_mutex_unlock(&g_pool.queue.lock);
    }
}

static void *accept_thread(void *arg) {
    accept_loop((accept_ctx *)arg);
    return NULL;
}

typedef struct {
    accept_ctx *ctx;
    pthread_t  *thread;
    int         created;
} accept_spawn;

/* Start accept_thread on the scheduler's native stack (see
 * resolve_spawn_thread in march_scheduler.c). */
static void accept_spawn_thread(void *arg) {
    accept_spawn *s = (accept_spawn *)arg;
    s->created = pthread_create(s->thread, NULL, accept_thread, s->ctx) == 0;
}

void march_http_server_listen(int64_t port, int64_t max_conns,
                               int64_t idle_timeout, void *pipeline,
                               void *release) {
    if (!pipeline) return;
    if (idle_timeout > 0) g_march_https.idle_secs = (int)idle_timeout;
    march_https_on_listen();
    /* The result releaser lives for the whole server run (see
     * march_http_internal.h); the stdlib passes HttpServer.release_conn. */
    g_march_http_release_clo = release;

    /* Every request on every thread reads these: stop counting references to
     * them, or the threads fight over the route table's refcounts. */
    march_immortalize_closure(pipeline);
    march_immortalize_closure(release);
    for (int i = 0; i < g_march_https.nlisteners; i++)
        march_immortalize_closure(g_march_https.listeners[i].pipeline);

    /* Ignore broken-pipe signals — send errors are handled explicitly. */
    signal(SIGPIPE, SIG_IGN);
    /* SA_ONSTACK: these can arrive on a green thread's 4 KiB stack; see
     * march_install_async_signal. */
    march_install_async_signal(SIGTERM, http_signal_handler);
    march_install_async_signal(SIGINT,  http_signal_handler);

    /* Pre-populate response caches (Date header, etc.) before accepting. */
    march_http_response_module_init();

    if (march_http_evloop_enabled()) {
        /* Event-loop mode: SO_REUSEPORT + kqueue/epoll, one thread per core.
         * The evloop creates its own listener fds — no single listen_fd
         * needed.  Measured 41% cheaper per request and ~60% higher throughput
         * than the pool on Linux/epoll; see march_http.h for the numbers and
         * the blocking-handler caveat that keeps it off by default. */
        fprintf(stderr, "march: HTTP server (event-loop) listening on port %lld\n",
                (long long)port);
        march_evloop_server_listen((int)port, pipeline);
        return;
    }

    /* ── Fallback: thread-per-connection with work queue ─────────── */
    /* It serves the main port and at most one extra cleartext HTTP/1.1
     * listener; anything else is the event loop's.  Refuse rather than
     * quietly serve less than was asked for. */
    {
        const march_http_listener_t *l = g_march_https.listeners;
        int n = g_march_https.nlisteners;
        int h1only = g_march_https.main_protos == 0
                     || g_march_https.main_protos == MTS_PROTO_HTTP1;
        if (n > 1 || (n == 1 && (l[0].tls || (l[0].protos != 0 && l[0].protos != MTS_PROTO_HTTP1)))
                || !h1only || g_march_https.http3) {
            fprintf(stderr, "march: HttpServer: the thread-pool server (MARCH_HTTP_EVLOOP=0) "
                            "serves one extra plain HTTP/1.1 listener at most and no HTTP/2 or HTTP/3; "
                            "this server needs the event-loop server\n");
            exit(1);
        }
    }
    /* Bootstrap mode (tls_wait_for_cert, no certificate yet): the HTTPS
     * port is bound by the accept loop once the first pair is installed. */
    int64_t listen_fd = march_https_awaiting_cert() ? -1 : tcp_listen_raw(port);
    if (listen_fd < 0 && !march_https_awaiting_cert()) {
        fprintf(stderr, "march_http_server_listen: tcp_listen(%lld) failed: %s\n",
                (long long)port, strerror(errno));
        return;
    }
    if (listen_fd >= 0) march_http_signal_ready();

    /* Handler execution model.
     *
     * Compiled March handlers must run with a scheduler-thread context: the
     * runtime's "local" refcount ops, TLS scratch buffers, and green-stack
     * setup all assume it.  Raw pthread-pool workers lack that context, which
     * (a) races non-atomic refcounts across concurrent workers -> heap
     * corruption / SIGSEGV, and (b) produces wrong output even single-threaded
     * (e.g. empty body / default content-type for HTML pages).
     *
     * Default: the historical thread pool (workers flag themselves via
     * march_rc_set_thread_concurrent(1) to at least make refcounts atomic).
     * MARCH_HTTP_SEQUENTIAL=1: serialize — handle each connection inline on
     * this accept loop, which IS a scheduler green thread, so handlers get the
     * correct context.  Combined with MARCH_NUM_SCHEDULERS=1 this matches the
     * interpreter's proven-correct single-threaded model.  Throughput is
     * bounded (extra connections wait in the listen backlog) but correctness
     * holds. */
    int sequential = (getenv("MARCH_HTTP_SEQUENTIAL") != NULL);
    if (!sequential) {
        /* max_conns is the concurrent-connection ceiling the pool grows to.
           It used to be accepted and discarded here, which is why
           HttpServer.max_connections had no effect and the real limit was
           whatever ncpus*2 happened to be. */
        march_http_pool_start_max(0 /* auto-detect from CPU count */,
                                  max_conns, pipeline);
        fprintf(stderr, "march: HTTP server listening on port %lld\n", (long long)port);
    } else {
        fprintf(stderr, "march: HTTP server listening on port %lld (sequential)\n",
                (long long)port);
    }

    /* The extra plain-HTTP listener (HttpServer.plain_listener). */
    int64_t plain_fd = -1;
    if (pool_plain_pipeline()) {
        int pport = g_march_https.listeners[0].port;
        plain_fd = tcp_listen_raw(pport);
        if (plain_fd < 0)
            fprintf(stderr, "march: plain listener on port %d failed: %s\n",
                    pport, strerror(errno));
        else
            fprintf(stderr, "march: plain HTTP listener on port %d\n", pport);
    }
    if (g_march_https.tls)
        fprintf(stderr, "march: HTTPS on port %lld\n", (long long)port);

    accept_ctx ctx = { port, listen_fd, plain_fd, pipeline, sequential };
    if (sequential) {
        /* Handlers run inline on this green thread and may park it. */
        accept_loop(&ctx);
    } else {
        /* The accept loop blocks in select(): run it on its own OS thread
         * and wait for that parked.  On this green thread it held its
         * scheduler thread for the life of the server, and with one
         * scheduler per CPU a one-CPU machine had none left, so anything a
         * handler started on the scheduler (Task.async, an actor call: a
         * depot Pool checkout) waited for ever.  It also had to leave QSBR
         * mode for the loop, or the pinned reclaim epoch kept every exited
         * proc (march_reclaim_block_begin). */
        pthread_t t;
        accept_spawn sp = { &ctx, &t, 0 };
        march_sched_run_on_sched_stack(accept_spawn_thread, &sp);
        if (sp.created) {
            march_sched_join_threads(&t, 1);
        } else {
            int switched = march_reclaim_block_begin();
            accept_loop(&ctx);
            march_reclaim_block_end(switched);
        }
    }
    listen_fd = ctx.listen_fd;   /* the loop binds it late in bootstrap mode */

    if (listen_fd >= 0) close((int)listen_fd);
    if (plain_fd >= 0) close((int)plain_fd);
    if (!sequential) march_http_pool_stop();
    /* End the green WebSocket handlers still parked on their sockets, or the
     * program would not exit until every client left. */
    march_ws_wake_all();
}

/* ── spawn_n / wait ──────────────────────────────────────────────────── */

/* Fork a child that serves exactly n requests on `port`, then exits.
 * Returns the child's pid once the child has bound the port, or -1 if the
 * fork failed or the child could not bind. */
int64_t march_http_server_spawn_n(int64_t port, int64_t n,
                                   int64_t max_conns, int64_t idle_timeout,
                                   void *pipeline, void *release) {
    int pipefd[2];
    if (pipe(pipefd) != 0) {
        perror("march_http_server_spawn_n: pipe");
        return -1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        perror("march_http_server_spawn_n: fork");
        close(pipefd[0]);
        close(pipefd[1]);
        return -1;
    }

    if (pid == 0) {
        /* ── child ── */
        close(pipefd[0]);
        /* The ready byte goes out from inside the listen, once the port is
         * bound (march_http_signal_ready); after n requests the release hook
         * sets g_http_shutdown and the listen returns. */
        g_spawn_n_ready_wr = pipefd[1];
        g_spawn_n_target = n > 0 ? n : 0;
        atomic_store(&g_spawn_n_served, 0);
        march_http_server_listen(port, max_conns, idle_timeout, pipeline, release);
        _exit(0);
    }

    /* ── parent ── */
    close(pipefd[1]);
    /* Wait for the ready byte so the caller can connect immediately.  EOF
     * means the child exited without binding: reap it and report failure. */
    char buf[1];
    ssize_t got;
    do { got = read(pipefd[0], buf, 1); } while (got < 0 && errno == EINTR);
    close(pipefd[0]);
    if (got != 1) {
        int status;
        (void)waitpid(pid, &status, 0);
        return -1;
    }
    return (int64_t)pid;
}

void march_http_server_wait(int64_t handle) {
    if (handle <= 0) return;
    pid_t pid = (pid_t)handle;
    int status = 0;
    waitpid(pid, &status, 0);
}

/* ── WebSocket builtins ───────────────────────────────────────────────── */

void march_ws_send_101(int64_t v, const char *key, size_t key_len);

void march_ws_handshake(int64_t fd, void *key_string) {
    if (!key_string) return;
    march_string *key = (march_string *)key_string;
    march_ws_send_101(fd, key->data, (size_t)key->len);
}

/* recv_all_bytes: read exactly `n` bytes from fd into buf. Returns 0 on
 * success, -1 on error or close.  Tries the (non-blocking) recv FIRST and
 * parks (march_sched_wait_fd) only when it reports EAGAIN: a frame's bytes
 * usually arrive together, and parking up front cost one fdwait wake-up
 * (up to a scheduler tick) per call, several calls per frame. */
/* How long a WebSocket frame that has started arriving may go without a
 * byte before the read gives up and reports the connection gone.  Without
 * it a peer that sent half a frame and stopped held the reader (and its
 * connection) for ever: WebSocket.select's timeout covers only the wait for
 * a frame's first byte.  An idle limit, not a whole-frame one, so a large
 * frame on a slow link still arrives.  MARCH_WS_FRAME_TIMEOUT_MS overrides
 * it (read once). */
#define WS_FRAME_IDLE_MS_DEFAULT 30000
static int64_t ws_frame_idle_ms(void) {
    static int64_t cached = -1;
    int64_t v = __atomic_load_n(&cached, __ATOMIC_RELAXED);
    if (v >= 0) return v;
    const char *e = getenv("MARCH_WS_FRAME_TIMEOUT_MS");
    long long n = e ? atoll(e) : 0;
    v = n > 0 ? (int64_t)n : WS_FRAME_IDLE_MS_DEFAULT;
    __atomic_store_n(&cached, v, __ATOMIC_RELAXED);
    return v;
}

/* The deadline for one wait inside a frame read: none while waiting for a
 * frame's first byte (an idle connection between frames is normal), the
 * idle limit from now once any byte of the frame has arrived. */
static int64_t ws_wait_deadline(int started) {
    return started ? march_now_ms() + ws_frame_idle_ms() : 0;
}

/* mid: this read continues a frame already started (its header has begun),
 * so every wait is bounded by ws_frame_idle_ms. */
static int recv_exact(int fd, uint8_t *buf, size_t n, int mid) {
    size_t got = 0;
    while (got < n) {
        /* Unmasked: MSG_DONTWAIT cannot block (march_preempt.h, "Exempt"). */
        ssize_t r = recv(fd, buf + got, n - got, MSG_DONTWAIT);
        /* march_errno_now(), not a direct `errno`: the wait above parked, so
         * on glibc the errno address clang computed before the park belongs
         * to the scheduler thread this green thread left (march_scheduler.h).
         * A real error read back as EAGAIN/EINTR is a busy retry loop; a
         * stale EAGAIN read as a real error is a spurious "recv failed". */
        int recv_errno = r < 0 ? march_errno_now() : 0;
        if (r < 0 && recv_errno == EINTR) continue;
        if (r < 0 && (recv_errno == EAGAIN || recv_errno == EWOULDBLOCK)) {
            /* <= 0: an error, or the mid-frame idle deadline passed. */
            if (march_sched_wait_fd(fd, 0, ws_wait_deadline(mid || got > 0)) <= 0) return -1;
            continue;
        }
        if (r <= 0) return -1;
        got += (size_t)r;
    }
    return 0;
}

/* ── WebSocket I/O over TLS (wss://) ──────────────────────────────────── */
/*
 * A WsSocket carries one Int. For a plain connection it is the fd; for a
 * wss:// connection it is fd | (session generation << 32), so a WebSocket
 * names its own TLS session and a reused fd number never finds another one
 * (march_ws_sock_value). Two kinds of operation touch a wss:// session:
 *
 *   - Reads (recv, select) and the 101 take a reference to the session from
 *     the registry, check it is still a live WebSocket and count themselves
 *     as touching the fd (ws_session_begin / mts_ws_enter) for as long as
 *     they run; march_ws_tls_teardown marks the session closed and, only
 *     when mts_ws_fd_busy says one is still running, shuts the socket down
 *     and waits for them (bounded) before it closes the fd.
 *   - Frame writes do not: send_frame, send_queued, the flusher and abort go
 *     through the socket's send queue, which holds its own session reference
 *     (q->sess). They are uses of the WsSocket's box, so march_ws_sock_done's
 *     drain wakes them and waits for them, and every write happens under
 *     q->mu while the queue is open; ws_sendq_teardown closes it under q->mu
 *     (and releases q->sess) before march_ws_sock_done returns. A use
 *     stranded past the drain's bound therefore never writes again.
 *
 * Invariant: on every upgrade path march_ws_sock_done runs before
 * march_ws_tls_teardown (ws_handler_task, ws_handler_thread, and the pool
 * worker's in-place upgrade; evloop_ws_handoff's spawn failure has no
 * socket). That ordering is what keeps close_notify from interleaving with
 * a queue write. So a task that sends after its handler returned gets an
 * error, never a freed session or someone else's connection.
 *
 * Frames go through the socket's send queue, as on ws:// ("Per-socket
 * FIFO send queue" below): each is encrypted when it is queued, and the
 * queue holds its ciphertext. Reads wait for the socket without any lock
 * and feed/read under the session lock only; the queue takes its mutex
 * first and the session lock second, and the read path never takes the
 * queue's mutex.
 */
#define WS_FD(v)   ((int)((int64_t)(v) & 0xffffffff))
#define WS_GEN(v)  ((uint32_t)(((uint64_t)(int64_t)(v)) >> 32))

int64_t march_ws_sock_value(int fd, march_tls_session_t *s) {
    return s ? ((int64_t)fd | ((int64_t)mts_gen(s) << 32)) : (int64_t)fd;
}

typedef struct ws_sendq ws_sendq_t;
static ws_sendq_t *ws_sendq_new(int fd, void *box, int tls, march_tls_session_t *s);
static void ws_sendq_close_box(ws_sendq_t *q, void *box);
static void ws_sendq_teardown(ws_sendq_t *q);
static void ws_sendq_unref(ws_sendq_t *q);

/* The send queue a WsSocket's handle box owns, or NULL (a box that is not
 * a WsSocket's, or a queue that could not be allocated). It lives in the box's spare word
 * (MARCH_HANDLE_SPARE, march_runtime.h): aux stays 1, the borrowed mark
 * Tls.handshake refuses. */
#define WS_BOX_SENDQ(box) (*(ws_sendq_t **)&MARCH_HANDLE_SPARE(box))

/* ── Dead-peer detection: TCP keepalive on upgraded WebSockets ──────────
 *
 * A WebSocket whose peer vanished (machine gone, network dropped, a FIN or
 * RST lost) would otherwise stay ESTABLISHED forever, its handler parked in
 * recv. The kernel's keepalive probes find it instead: once they go
 * unanswered the socket gets an error (ETIMEDOUT), the parked reader wakes,
 * the read fails, and recv returns Close(1001, "going away") as for any
 * failed read; sends fail too. No timer of ours and nothing per frame: the
 * options are set once, at upgrade.
 *
 *   MARCH_WS_KEEPALIVE_IDLE      seconds of silence before the first probe
 *                                (default 60; 0 turns all of this off)
 *   MARCH_WS_KEEPALIVE_INTERVAL  seconds between probes (default 10)
 *   MARCH_WS_KEEPALIVE_COUNT     unanswered probes before the peer is dead
 *                                (default 3)
 *
 * Read once per process. A value that is not a whole number, or is outside
 * its range, falls back to its default. The ranges are Linux's own limits
 * (TCP_KEEPIDLE / TCP_KEEPINTVL <= 32767, TCP_KEEPCNT <= 127), applied on
 * every platform so a setting means the same everywhere: IDLE 0..32767 (0
 * disables), INTERVAL 1..32767, COUNT 1..127. Without that, an over-range
 * value would fail its setsockopt silently and leave the kernel's own idle
 * time (7200 s) while TCP_USER_TIMEOUT followed the variable.
 *
 * Linux also gets TCP_USER_TIMEOUT = (idle + interval * count) * 1000 ms:
 * keepalive probes only go out on an idle socket, so a peer that dies with
 * our data unacknowledged would otherwise sit through the full
 * retransmission backoff (~15 min); the user timeout bounds that by the same
 * budget. It also takes over the keepalive verdict on Linux (dead once
 * nothing was received for that long and a probe went unanswered), which is
 * the same deadline. It is set only with SO_KEEPALIVE: alone, with nothing
 * probing, it would only add the cost below.
 *
 * That cost: live peers are not all safe. When our send queue is blocked on
 * a peer's zero receive window, Linux's zero-window probe timer
 * (tcp_probe_timer, net/ipv4/tcp_timer.c) aborts the connection once
 * TCP_USER_TIMEOUT has passed since the FIRST zero-window probe
 * (icsk_probes_tstamp), which is cleared only when the window reopens
 * (tcp_ack_probe), not when the peer ACKs a probe. So on Linux a peer that
 * stops reading for longer than idle + interval * count (its receive window
 * stays full) may be closed too, like a dead peer, although it answers
 * every probe. Raise the variables if such peers must survive.
 *
 * Every option is behind #ifdef and a failed setsockopt is ignored:
 * detection is best effort, and some platforms lack some options (macOS
 * spells the idle time TCP_KEEPALIVE and has no TCP_USER_TIMEOUT).
 *
 * Applied in march_ws_sock_new, which every upgrade path goes through: the
 * green-thread handler (ws_handler_body), the MARCH_WS_OS_THREADS=1 paths
 * (ws_handler_body on its own thread, and the pool worker's in-place
 * upgrade) and the one-connection-per-thread server; for ws:// and wss://
 * alike, the TLS session running over the same TCP descriptor. Plain HTTP
 * connections never get it. */
#define WS_KA_DEFAULT_IDLE      60
#define WS_KA_DEFAULT_INTERVAL  10
#define WS_KA_DEFAULT_COUNT     3

static int ws_ka_idle, ws_ka_interval, ws_ka_count;
static pthread_once_t ws_ka_once = PTHREAD_ONCE_INIT;

/* Linux's limits (include/net/tcp.h MAX_TCP_KEEPIDLE, MAX_TCP_KEEPINTVL,
 * MAX_TCP_KEEPCNT), used on every platform. */
#define WS_KA_MAX_IDLE      32767
#define WS_KA_MAX_INTERVAL  32767
#define WS_KA_MAX_COUNT     127

/* The whole number [name] holds, if it is in [min, max]; else [dflt]. */
static int ws_ka_env(const char *name, int dflt, long min, long max) {
    const char *e = getenv(name);
    if (!e || !*e) return dflt;
    char *end = NULL;
    errno = 0;
    long x = strtol(e, &end, 10);
    if (errno || end == e || *end != '\0' || x < min || x > max) return dflt;
    return (int)x;
}

static void ws_ka_init(void) {
    ws_ka_idle     = ws_ka_env("MARCH_WS_KEEPALIVE_IDLE",     WS_KA_DEFAULT_IDLE,     0, WS_KA_MAX_IDLE);
    ws_ka_interval = ws_ka_env("MARCH_WS_KEEPALIVE_INTERVAL", WS_KA_DEFAULT_INTERVAL, 1, WS_KA_MAX_INTERVAL);
    ws_ka_count    = ws_ka_env("MARCH_WS_KEEPALIVE_COUNT",    WS_KA_DEFAULT_COUNT,    1, WS_KA_MAX_COUNT);
}

static void ws_keepalive_apply(int fd) {
    pthread_once(&ws_ka_once, ws_ka_init);
    if (ws_ka_idle == 0 || fd < 0) return;
    int one = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof one) != 0) return;
#if defined(TCP_KEEPIDLE)
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &ws_ka_idle, sizeof ws_ka_idle);
#elif defined(TCP_KEEPALIVE)
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &ws_ka_idle, sizeof ws_ka_idle);
#endif
#if defined(TCP_KEEPINTVL)
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &ws_ka_interval, sizeof ws_ka_interval);
#endif
#if defined(TCP_KEEPCNT)
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &ws_ka_count, sizeof ws_ka_count);
#endif
#if defined(TCP_USER_TIMEOUT)
    {
        /* At most (32767 + 32767 * 127) * 1000 ~ 4.2e9: no overflow in
         * long long, but past INT_MAX (the kernel takes an int >= 0). */
        long long ms = ((long long)ws_ka_idle + (long long)ws_ka_interval * ws_ka_count) * 1000;
        int ut = ms > INT_MAX ? INT_MAX : (int)ms;
        (void)setsockopt(fd, IPPROTO_TCP, TCP_USER_TIMEOUT, &ut, sizeof ut);
    }
#endif
}

/* WsSocket(box): header(16) + one field, a TCP_BORROWED handle box over [v]
 * (stdlib/websocket.march: `opaque type WsSocket = WsSocket(Socket)`). The
 * box is never released onto the fd: the server closes the connection.
 * The box also owns the socket's send queue (ws_sendq_t), ws:// and wss://
 * alike; a wss:// queue holds a reference to the TLS session [v] names
 * (none if the session is gone already: the queue then starts closed). */
static void ws_box_spare_free(void *spare);
void *march_ws_sock_new(int64_t v, void **box_out) {
    /* Before any box holds a queue, so no destructor can miss it. */
    march_handle_set_spare_free(box_spare_free);
    void *box = march_handle_new(MARCH_HANDLE_TCP_BORROWED, v, 1);  /* aux 1: borrowed (Socket.borrow) */
    ws_keepalive_apply(WS_FD(v));   /* ws:// and wss://, every upgrade path */
    if (WS_GEN(v) == 0) {
        WS_BOX_SENDQ(box) = ws_sendq_new(WS_FD(v), box, 0, NULL);
    } else {
        march_tls_session_t *s = mts_registry_acquire(WS_FD(v), WS_GEN(v));
        ws_sendq_t *q = ws_sendq_new(WS_FD(v), box, 1, s);
        if (!q && s) mts_free(s);
        WS_BOX_SENDQ(box) = q;
    }
    void *ws_sock = march_alloc(16 + 8);
    *(void **)((char *)ws_sock + 16) = box;   /* the WsSocket owns one reference */
    march_incrc(box);                         /* ... and the caller another */
    *box_out = box;
    return ws_sock;
}

void march_ws_sock_done(void *box) {
    ws_sendq_t *q = WS_BOX_SENDQ(box);
    if (q) ws_sendq_close_box(q, box);   /* before the drain's shutdown: see there */
    /* The caller closes (or tears down) the fd next: drain, as for a Conn.
     * The drain wakes a flusher parked on the socket (shutdown + fd-wait
     * cancel); it fails the queue and leaves. */
    int drained = (int)march_handle_close_drain(box, MARCH_BORROWED_DRAIN_MS);
    if (q) {
        /* Drained: nothing is in flight, so the box's reference goes now.
         * Not drained: a stranded use may still reach the queue through the
         * box, so the box keeps its reference and its destructor drops it
         * (ws_box_spare_free) once the last box reference -- which
         * every use holds -- is gone. */
        if (drained) WS_BOX_SENDQ(box) = NULL;
        ws_sendq_teardown(q);
        if (drained) ws_sendq_unref(q);
    }
    /* Timed out: the sticky cancel stayed; the caller closes the fd next. */
    if (!drained) march_handle_fd_closing((int64_t)(uint32_t)MARCH_HANDLE_RAW(box));
    march_decrc(box);
}

/* The live wss:// session [v] names, referenced and counted as touching the
 * fd (release with ws_session_done), or NULL when it is gone. */
static march_tls_session_t *ws_session_begin(int64_t v) {
    march_tls_session_t *s = mts_registry_acquire(WS_FD(v), WS_GEN(v));
    if (!s) return NULL;
    if (!mts_ws_enter(s)) { mts_free(s); return NULL; }
    return s;
}

static void ws_session_done(march_tls_session_t *s) {
    mts_ws_leave(s);
    mts_free(s);
}

/* wss:// reads.  noinline, and apart from ws_recv_exact, for its 16 KB
 * ciphertext buffer: a function's frame is allocated whole on entry, so
 * with this inline every plain ws:// handler parked in a read would sit on
 * 16 KB of stack it never uses (a parked WebSocket's resident cost is its
 * stack depth). */
__attribute__((noinline))
static int ws_recv_exact_tls(int64_t v, uint8_t *buf, size_t n, int mid) {
    march_tls_session_t *s = ws_session_begin(v);
    if (!s) return -1;
    int fd = WS_FD(v), rc = 0;
    size_t got = 0;
    while (got < n) {
        size_t k = 0;
        mts_lock(s);
        mts_rc r = mts_read(s, buf + got, n - got, &k);
        mts_unlock(s);
        got += k;
        if (k > 0) continue;
        if (r == MTS_EOF || r == MTS_FAIL) { rc = -1; break; }
        char tmp[16384];
        /* Unmasked: MSG_DONTWAIT cannot block (march_preempt.h, "Exempt"). */
        ssize_t m = recv(fd, tmp, sizeof tmp, MSG_DONTWAIT);
        int e = m < 0 ? march_errno_now() : 0;     /* may have parked before */
        if (m < 0 && e == EINTR) continue;
        if (m < 0 && (e == EAGAIN || e == EWOULDBLOCK)) {
            /* Nothing buffered: park until readable (bounded once the
             * frame has started, as in recv_exact), then retry. */
            if (march_sched_wait_fd(fd, 0, ws_wait_deadline(mid || got > 0)) <= 0) { rc = -1; break; }
            continue;
        }
        if (m <= 0) { rc = -1; break; }
        mts_lock(s);
        int f = mts_feed(s, tmp, (size_t)m);
        mts_unlock(s);
        if (f != 0) { rc = -1; break; }
    }
    ws_session_done(s);
    return rc;
}

static int ws_recv_exact(int64_t v, uint8_t *buf, size_t n, int mid) {
    if (WS_GEN(v) == 0) return recv_exact(WS_FD(v), buf, n, mid);
    return ws_recv_exact_tls(v, buf, n, mid);
}

/* Frames up to this size are read straight into a buffer of their full
 * declared size.  A larger one grows its buffer as its bytes arrive
 * (doubling, from this size), so the memory a frame holds is at most about
 * twice what the peer has actually sent: a header that merely claims 16 MiB
 * no longer makes the reader allocate 16 MiB. */
#define WS_PREALLOC_MAX (64 * 1024)

/* Read a len-byte payload (mid-frame) into a malloc'd buffer of len + 1
 * bytes, grown as data arrives.  *out is always set (NULL or a buffer the
 * caller frees, on failure too).  0 ok, -1 failure. */
static int ws_recv_payload(int64_t sock, uint8_t **out, size_t len) {
    size_t cap = len < WS_PREALLOC_MAX ? len : WS_PREALLOC_MAX;
    uint8_t *buf = malloc(cap + 1);
    *out = buf;
    if (!buf) return -1;
    size_t got = 0;
    while (got < len) {
        if (got == cap) {
            size_t ncap = cap * 2 < len ? cap * 2 : len;
            uint8_t *nb = realloc(buf, ncap + 1);
            if (!nb) return -1;
            buf = nb; *out = buf; cap = ncap;
        }
        if (ws_recv_exact(sock, buf + got, cap - got, 1) < 0) return -1;
        got = cap;
    }
    return 0;
}

static int ws_send_all_cb(int fd, const void *buf, size_t n) {
    return send_all_parked(fd, (const char *)buf, n, NULL) < 0 ? -1 : 0;
}

/* Write a then b with sendmsg (one syscall for both in the usual case),
 * with send_all_parked's semantics: MSG_DONTWAIT, no SIGPIPE, park on a full
 * send buffer, resume after partial writes.  0 ok, -1 on failure. */
static int send2_parked(int fd, const void *a, size_t al, const void *b, size_t bl) {
    struct iovec iov[2];
    int cnt = 0;
    if (al) { iov[cnt].iov_base = (void *)a; iov[cnt].iov_len = al; cnt++; }
    if (bl) { iov[cnt].iov_base = (void *)b; iov[cnt].iov_len = bl; cnt++; }
    struct iovec *cur = iov;
    int flags = MSG_DONTWAIT;
#if defined(MSG_NOSIGNAL)
    flags |= MSG_NOSIGNAL;
#endif
    fd_ensure_nosigpipe(fd);
    while (cnt > 0) {
        struct msghdr mh;
        memset(&mh, 0, sizeof mh);
        mh.msg_iov = cur;
        mh.msg_iovlen = cnt;
        /* Unmasked: MSG_DONTWAIT cannot block (march_preempt.h, "Exempt"). */
        ssize_t n = sendmsg(fd, &mh, flags);
        int e = n < 0 ? march_errno_now() : 0;
        if (n < 0) {
            if (e == EINTR) continue;
            if (e == EAGAIN || e == EWOULDBLOCK) {
                if (march_sched_wait_fd(fd, 1, 0) < 0) return -1;
                continue;
            }
            return -1;
        }
        if (n == 0) return -1;
        while (n > 0 && cnt > 0) {
            if ((size_t)n >= cur->iov_len) {
                n -= (ssize_t)cur->iov_len;
                cur++;
                cnt--;
            } else {
                cur->iov_base = (char *)cur->iov_base + n;
                cur->iov_len -= (size_t)n;
                n = 0;
            }
        }
    }
    return 0;
}

/* wss:// only, for the 101 response: encrypt [a] and write all of it,
 * parking for the socket. Called before march_ws_sock_new makes the
 * socket's send queue, while nothing else can write to the connection (no
 * WsSocket exists yet), and returns only once every byte is written (or
 * the socket failed), so the queue's first write follows the whole 101.
 * 0 ok, -1 on failure. */
static int ws_tls_send_all(int64_t v, const void *a, size_t al) {
    march_tls_session_t *s = ws_session_begin(v);
    if (!s) return -1;
    mts_lock(s);
    int ok = mts_write(s, a, al) == 0;
    size_t n = ok ? mts_out_len(s) : 0;
    char *buf = n ? malloc(n) : NULL;
    if (n && !buf) ok = 0;
    if (!ok) {
        /* A failed write or out of memory: drop whatever output the session
         * holds (the encrypted 101, or a failed write's leftovers) rather
         * than leave it to precede the first queued frame. */
        char junk[256];
        while (mts_take_out(s, junk, sizeof junk) > 0) { }
    }
    if (buf) n = mts_take_out(s, buf, n);
    mts_unlock(s);
    int rc = !ok ? -1 : (n > 0 && ws_send_all_cb(WS_FD(v), buf, n) < 0) ? -1 : 0;
    /* Any failure leaves the stream short of a whole 101 (or cut inside
     * it): nothing may follow at teardown (mts_ws_mute; locks internally,
     * so after mts_unlock). */
    if (rc < 0) mts_ws_mute(s);
    free(buf);
    ws_session_done(s);
    return rc;
}

/* Send a then b (either may be empty) as one unit. 0 ok, -1 on failure.
 * wss:// frames never come here (they go through the send queue); on
 * wss:// only the 101 does, with b empty. */
static int ws_send_bufs(int64_t v, const void *a, size_t al, const void *b, size_t bl) {
    int fd = WS_FD(v);
    if (WS_GEN(v) == 0) return send2_parked(fd, a, al, b, bl);
    if (bl) return -1;
    return ws_tls_send_all(v, a, al);
}

/* ── Per-socket FIFO send queue (ws:// and wss://) ────────────────────── */
/*
 * Every frame sent on a WebSocket goes through its socket's queue, a
 * singly linked list of frames under one mutex, so frames leave in the
 * order the calls appended them whichever call made them:
 *
 *   send_queued (march_ws_send_queued) never parks. It appends the frame,
 *     holding a reference to the frame's String (no copy), and when no one
 *     is flushing makes one non-blocking write pass. It refuses the frame
 *     (returns 0, nothing queued) only when the bytes already queued plus
 *     this frame would pass MARCH_WS_SENDQ_MAX (default 1 MiB) -- a peer
 *     that stopped reading -- or the socket is closed.
 *   send_frame (march_ws_send) appends too, then returns only once its own
 *     frame is written (or the socket failed), parking meanwhile.
 *
 * One flusher at a time: [flushing] is owned by whoever writes. A caller
 * that finds it clear takes it and writes what the socket accepts; if bytes
 * remain it hands the role to a lazily spawned green "flusher" task, which
 * parks on march_sched_wait_fd(fd, 1, 0) and drains the queue, clearing
 * [flushing] when the queue is empty or the socket fails. A send_frame that
 * finds a flusher at work waits for its frame (parked as a green thread,
 * on [cv] as an OS thread); the flusher marks it done. The socket write
 * itself is a non-blocking sendmsg made under the mutex (a whole batch of
 * frames, header and payload iovecs, per call); no one parks holding it.
 *
 * Lifetime: the WsSocket's handle box owns the queue (WS_BOX_SENDQ) and a
 * flusher task holds a reference of its own (refs), plus one to the box.
 * The task enters the box like any use (march_handle_enter), so the
 * server's close_drain waits for it -- and wakes it: the fd-wait cancel
 * makes its wait fail, it fails the queue and leaves. A task that only
 * starts after the close finds the box closed and fails the queue without
 * touching the socket. march_ws_sock_done then drops every queued frame
 * (decref'ing its string, waking any waiter) and the box's reference --
 * or, when its drain timed out (a use stranded in flight), leaves that
 * reference to the box's destructor (ws_box_spare_free).
 *
 * wss:// uses the same queue, with the same cap, flusher, waiters,
 * teardown and abort, but its items are TLS records, not header + payload:
 *
 *   - A frame is encrypted as it is queued, under q->mu (ws_item_seal_locked):
 *     mts_lock, mts_write of header and payload, then ALL the session's
 *     pending output (including anything a read left there, such as a TLS
 *     1.3 KeyUpdate reply) moves into the item, mts_unlock, append. As both
 *     happen under q->mu, ciphertext order is queue order is wire order.
 *     Lock order: q->mu, then the session lock; the read path
 *     (ws_recv_exact_tls) takes only the session lock.
 *   - The cap is checked before encrypting, on the frame's plaintext size,
 *     with the ws:// rule: a TLS record can never be taken back. Queued
 *     bytes count unwritten ciphertext (slightly more than the plaintext).
 *   - A failed mts_write breaks the session: the queue fails.
 *   - Queued records are only ever dropped when the connection ends
 *     (failure, close, abort). The TLS stream then has a gap or a cut
 *     record, so the queue marks itself [tls_dirty] and its teardown burns
 *     the session's close_notify (mts_shutdown, output discarded) and mutes
 *     the session (mts_ws_mute). The later march_ws_tls_teardown sends
 *     nothing after a partly written record ONLY because it checks
 *     mts_ws_muted and then skips its own shutdown-and-send (a second
 *     SSL_shutdown could otherwise queue an alert behind the cut record).
 *   - The queue holds a session reference (q->tls) from march_ws_sock_new
 *     until its teardown, so an encryption never meets a freed session.
 *
 * The flusher and march_ws_tls_teardown: the flusher does not count itself
 * as touching the fd (mts_ws_enter). It does not need to: it is a use of
 * the box, so march_ws_sock_done's drain wakes it and waits for it to leave
 * before ws_sendq_teardown runs, and march_ws_tls_teardown only runs after
 * march_ws_sock_done on every upgrade path. A flusher stranded past the
 * drain's bound still cannot write: every write happens under q->mu and
 * only while the queue is open, and ws_sendq_teardown closes it under q->mu
 * before march_ws_sock_done returns, so close_notify never interleaves with
 * a queue write.
 */
#define WS_SENDQ_IOV 64
#define WS_SENDQ_DEFAULT_MAX ((size_t)1 << 20)

typedef struct ws_sendq_waiter {
    march_proc *proc;   /* green thread to wake, or NULL: an OS thread on cv */
    int         done;   /* the frame was written (ok) or dropped (!ok) */
    int         ok;
} ws_sendq_waiter;

typedef struct ws_sendq_item {
    struct ws_sendq_item *next;
    march_string    *s;        /* the payload, one reference; NULL: none */
    size_t           off;      /* bytes of hdr + payload (or of ct) written so far */
    uint8_t          hdr[10];
    uint8_t          hdr_len;
    uint8_t         *ct;       /* wss://: the frame's TLS records (malloc'd), with
                                  s NULL and hdr_len 0; NULL on ws:// */
    size_t           ct_len;
    ws_sendq_waiter *waiter;   /* a send_frame waiting for this frame */
} ws_sendq_item;

struct ws_sendq {
    box_spare_t     spare;         /* first: see WS_BOX_SENDQ */
    pthread_mutex_t mu;
    pthread_cond_t  cv;            /* OS-thread waiters (send_frame off a green thread) */
    _Atomic int     refs;          /* the box's one + one per flusher task */
    int             fd;
    void           *box;           /* the WsSocket's handle box (not a reference) */
    ws_sendq_item  *head, *tail;
    size_t          queued_bytes;  /* unwritten bytes of every queued frame */
    int             flushing;      /* someone owns the write side */
    int             closed;        /* torn down or failed: queue nothing more */
    int             tls;           /* a wss:// queue */
    int             tls_dirty;     /* wss://: records were dropped or cut */
    march_tls_session_t *sess;     /* wss://: one session reference, until teardown */
};

/* MARCH_WS_SENDQ_MAX: the per-socket cap in bytes, read once. A positive
 * whole number of bytes, nothing else: anything else ("1MiB", "64k", "",
 * "0", "-1", an overflow) falls back to the default, 1 MiB, rather than
 * being read as its leading digits ("1MiB" used to mean 1 byte). */
static size_t ws_sendq_max(void) {
    static _Atomic size_t cached = 0;
    size_t m = atomic_load_explicit(&cached, memory_order_relaxed);
    if (m) return m;
    const char *e = getenv("MARCH_WS_SENDQ_MAX");
    char *end = NULL;
    long long x = 0;
    int ok = 0;
    if (e && *e) {
        errno = 0;
        x = strtoll(e, &end, 10);
        ok = errno == 0 && end != e && *end == '\0' && x > 0;
    }
    m = ok ? (size_t)x : WS_SENDQ_DEFAULT_MAX;
    atomic_store_explicit(&cached, m, memory_order_relaxed);
    return m;
}

static ws_sendq_t *ws_sendq_new(int fd, void *box, int tls, march_tls_session_t *s) {
    /* The handler thread got the fd back in blocking mode, and macOS does
     * not honour MSG_DONTWAIT on a blocking socket's sendmsg: a full send
     * buffer blocked the "non-blocking" write. Every read and write on a
     * WsSocket already handles EAGAIN by parking (recv_exact,
     * send2_parked, ws_sendq_drain), so the descriptor itself goes
     * non-blocking -- before the allocation, so the fd mode is the same
     * whether or not the queue exists (a failed calloc falls back to the
     * direct, parking write path on the same non-blocking fd on ws://; on
     * wss:// the queue is the only frame write path, so sends are refused).
     * [s]: a wss:// queue's session reference, now the queue's. */
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0 && !(fl & O_NONBLOCK)) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
    { int one = 1; (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one); }
#endif
    ws_sendq_t *q = calloc(1, sizeof *q);
    if (!q) return NULL;           /* no queue: see above (the caller keeps [s]) */
    q->spare.release = ws_box_spare_free;
    pthread_mutex_init(&q->mu, NULL);
    pthread_cond_init(&q->cv, NULL);
    atomic_init(&q->refs, 1);
    q->fd = fd;
    q->box = box;
    q->tls = tls;
    q->sess = s;
    if (tls && !s) q->closed = 1;  /* the session is gone: every send is refused */
    return q;
}

static void ws_sendq_unref(ws_sendq_t *q) {
    if (atomic_fetch_sub_explicit(&q->refs, 1, memory_order_acq_rel) != 1) return;
    if (q->sess) mts_free(q->sess);   /* teardown normally released it */
    pthread_cond_destroy(&q->cv);
    pthread_mutex_destroy(&q->mu);
    free(q);
}

/* A close code an endpoint may send (RFC 6455 7.4): 1000-1003, 1007-1014,
 * 3000-4999.  WebSocket.abort's and WebSocket.close's refinements already
 * require one; this is the backstop for a value that reached the runtime
 * anyway (1004/1005/1006/1015 are reserved and must never be sent): it
 * becomes 1011, internal error. */
static uint16_t ws_abort_close_code(int64_t code) {
    if ((code >= 1000 && code <= 1003) || (code >= 1007 && code <= 1014) ||
        (code >= 3000 && code <= 4999))
        return (uint16_t)code;
    return 1011;
}

/* The bytes of [r] a Close frame carries: at most 123 (a control frame's
 * payload is at most 125, two of them the code), cut before a UTF-8
 * sequence rather than through it (the reason must be valid UTF-8). */
static size_t ws_close_reason_len(const march_string *r) {
    size_t n = r ? (size_t)r->len : 0;
    if (n <= 123) return n;
    n = 123;
    while (n > 0 && ((uint8_t)r->data[n] & 0xC0) == 0x80) n--;   /* a continuation byte */
    return n;
}

static inline size_t ws_item_len(const ws_sendq_item *it) {
    if (it->ct) return it->ct_len;
    return (size_t)it->hdr_len + (it->s ? (size_t)it->s->len : 0);
}

/* A queue item for [frame] (a WsFrame, tag layout above march_ws_recv):
 * the header, and the payload String with a reference of the item's own.
 * NULL for an unknown tag or out of memory. */
static ws_sendq_item *ws_item_new(void *frame) {
    int32_t tag = *(int32_t *)((char *)frame + 8);
    uint8_t opcode;
    march_string *s = NULL;
    switch (tag) {
        case 0:  /* TextFrame(String) */
        case 1:  /* BinaryFrame(String) */
            opcode = tag == 0 ? 0x01 : 0x02;
            s = *(march_string **)((char *)frame + 16);
            march_incrc(s);
            break;
        case 2: opcode = 0x09; break;   /* Ping */
        case 3: opcode = 0x0A; break;   /* Pong */
        case 4: {                       /* Close(Int, String): status + reason */
            opcode = 0x08;
            uint16_t code = ws_abort_close_code(*(int64_t *)((char *)frame + 16));
            march_string *reason = *(march_string **)((char *)frame + 24);
            size_t rl = ws_close_reason_len(reason);
            s = (march_string *)march_string_alloc((int64_t)(2 + rl));
            s->data[0] = (char)((code >> 8) & 0xFF);
            s->data[1] = (char)(code & 0xFF);
            if (rl) memcpy(s->data + 2, reason->data, rl);
            break;
        }
        default:
            return NULL;
    }
    ws_sendq_item *it = malloc(sizeof *it);
    if (!it) { march_decrc(s); return NULL; }
    it->next = NULL;
    it->s = s;
    it->off = 0;
    it->ct = NULL;
    it->ct_len = 0;
    it->waiter = NULL;
    size_t n = s ? (size_t)s->len : 0;
    it->hdr[0] = 0x80 | opcode;    /* FIN=1, RSV=0; server frames are unmasked */
    if (n < 126) {
        it->hdr[1] = (uint8_t)n;
        it->hdr_len = 2;
    } else if (n < 65536) {
        it->hdr[1] = 126;
        it->hdr[2] = (uint8_t)(n >> 8);
        it->hdr[3] = (uint8_t)(n & 0xFF);
        it->hdr_len = 4;
    } else {
        it->hdr[1] = 127;
        for (int i = 0; i < 8; i++)
            it->hdr[2 + i] = (uint8_t)(((uint64_t)n >> (56 - 8 * i)) & 0xFF);
        it->hdr_len = 10;
    }
    return it;
}

/* Under q->mu (or before the item is shared): release the item, telling a
 * waiting send_frame how its frame ended. */
static void ws_item_done(ws_sendq_t *q, ws_sendq_item *it, int ok) {
    march_decrc(it->s);
    free(it->ct);
    ws_sendq_waiter *w = it->waiter;
    if (w) {
        w->ok = ok;
        w->done = 1;
        if (w->proc) march_sched_wake(w->proc);   /* a permit if it has not parked yet */
        else if (q) pthread_cond_broadcast(&q->cv);
    }
    free(it);
}

/* Under q->mu: drop every queued frame and refuse new ones. */
static void ws_sendq_fail_locked(ws_sendq_t *q) {
    q->closed = 1;
    if (q->tls && q->head) q->tls_dirty = 1;   /* records dropped: a gap in the stream */
    ws_sendq_item *it = q->head;
    q->head = q->tail = NULL;
    q->queued_bytes = 0;
    while (it) {
        ws_sendq_item *nx = it->next;
        ws_item_done(q, it, 0);
        it = nx;
    }
}

/* Under q->mu, wss:// queue open: replace [it]'s header and payload with
 * the TLS records that carry them, plus whatever output the session
 * already held (a read can leave some, e.g. a KeyUpdate reply), all of it
 * in order. 0 ok; -1 when the session failed (or out of memory): the
 * records it may have produced are lost, so the caller fails the queue,
 * marks it dirty and refuses the frame. */
static int ws_item_seal_locked(ws_sendq_t *q, ws_sendq_item *it) {
    march_tls_session_t *s = q->sess;
    size_t pl = it->s ? (size_t)it->s->len : 0;
    mts_lock(s);
    int ok = mts_write(s, it->hdr, it->hdr_len) == 0
             && (pl == 0 || mts_write(s, it->s->data, pl) == 0);
    size_t n = ok ? mts_out_len(s) : 0;
    uint8_t *ct = n ? malloc(n) : NULL;
    size_t got = ct ? mts_take_out(s, ct, n) : 0;
    mts_unlock(s);
    if (!ok || got == 0) { free(ct); return -1; }
    march_decrc(it->s);
    it->s = NULL;
    it->hdr_len = 0;
    it->ct = ct;
    it->ct_len = got;
    return 0;
}

/* Under q->mu: [n] bytes left the socket; retire the frames they finish. */
static void ws_sendq_consume(ws_sendq_t *q, size_t n) {
    while (n > 0 && q->head) {
        ws_sendq_item *it = q->head;
        size_t left = ws_item_len(it) - it->off;
        if (n < left) {
            it->off += n;
            q->queued_bytes -= n;
            return;
        }
        n -= left;
        q->queued_bytes -= left;
        q->head = it->next;
        if (!q->head) q->tail = NULL;
        ws_item_done(q, it, 1);
    }
}

/* Under q->mu, by the owner of [flushing]: write what the socket takes
 * without waiting. 1 when the queue is empty, 0 when the socket is full and
 * bytes remain, -1 on a write error. Never parks. */
static int ws_sendq_write(ws_sendq_t *q) {
    int flags = MSG_DONTWAIT;
#if defined(MSG_NOSIGNAL)
    flags |= MSG_NOSIGNAL;
#endif
    for (;;) {
        struct iovec iov[WS_SENDQ_IOV];
        int cnt = 0;
        size_t want = 0;
        for (ws_sendq_item *it = q->head; it && cnt + 2 <= WS_SENDQ_IOV; it = it->next) {
            size_t off = it->off;
            if (it->ct) {                 /* wss://: TLS records */
                if (off < it->ct_len) {
                    iov[cnt].iov_base = it->ct + off;
                    iov[cnt].iov_len = it->ct_len - off;
                    want += iov[cnt].iov_len;
                    cnt++;
                }
                continue;
            }
            if (off < it->hdr_len) {
                iov[cnt].iov_base = it->hdr + off;
                iov[cnt].iov_len = it->hdr_len - off;
                want += iov[cnt].iov_len;
                cnt++;
                off = 0;
            } else {
                off -= it->hdr_len;
            }
            size_t plen = it->s ? (size_t)it->s->len : 0;
            if (off < plen) {
                iov[cnt].iov_base = it->s->data + off;
                iov[cnt].iov_len = plen - off;
                want += iov[cnt].iov_len;
                cnt++;
            }
        }
        if (cnt == 0) return 1;
        struct msghdr mh;
        memset(&mh, 0, sizeof mh);
        mh.msg_iov = iov;
        mh.msg_iovlen = cnt;
        /* Unmasked: MSG_DONTWAIT on an O_NONBLOCK fd cannot block
         * (march_preempt.h, "Exempt"). */
        ssize_t n = sendmsg(q->fd, &mh, flags);
        int e = n < 0 ? march_errno_now() : 0;
        if (n < 0) {
            if (e == EINTR) continue;
            if (e == EAGAIN || e == EWOULDBLOCK) return 0;
            return -1;
        }
        if (n == 0) return -1;
        ws_sendq_consume(q, (size_t)n);
        if ((size_t)n < want) return q->head ? 0 : 1;   /* the socket is full */
    }
}

/* Under q->mu, by the owner of [flushing]: write, parking for the socket
 * between passes (the mutex is released while parked), until the queue is
 * empty (1, [flushing] cleared), the socket fails (-1, the queue failed and
 * [flushing] cleared) or [mine] is done with frames still queued (0: the
 * caller still owns [flushing] and must hand it on). */
static int ws_sendq_drain(ws_sendq_t *q, ws_sendq_waiter *mine) {
    for (;;) {
        int r = q->closed ? -1 : ws_sendq_write(q);
        if (r != 0) {
            if (r < 0) ws_sendq_fail_locked(q);
            q->flushing = 0;
            return r;
        }
        if (mine && mine->done) return 0;
        pthread_mutex_unlock(&q->mu);
        int w = march_sched_wait_fd(q->fd, 1, 0);
        pthread_mutex_lock(&q->mu);
        if (w < 0) {
            ws_sendq_fail_locked(q);
            q->flushing = 0;
            return -1;
        }
    }
}

/* The background flusher: owns [flushing] from its spawner. */
static void ws_sendq_flusher(void *arg) {
    ws_sendq_t *q = (ws_sendq_t *)arg;
    void *box = q->box;
    int64_t v = march_handle_enter(box, MARCH_HANDLE_TCP);
    pthread_mutex_lock(&q->mu);
    if (v == -1) {
        /* Closed before this task ran: the socket may be gone, so fail the
         * queue (waking any send_frame) without touching it. */
        ws_sendq_fail_locked(q);
        q->flushing = 0;
    } else {
        (void)ws_sendq_drain(q, NULL);
    }
    pthread_mutex_unlock(&q->mu);
    if (v != -1) march_handle_leave(box);
    march_decrc(box);
    ws_sendq_unref(q);
}

/* Called without q->mu by the owner of [flushing] (inside a use of the box)
 * when frames remain: pass the role to a flusher task. If no task can be
 * spawned, drain here (parking) rather than strand the queue. */
static void ws_sendq_hand_off(ws_sendq_t *q) {
    atomic_fetch_add_explicit(&q->refs, 1, memory_order_relaxed);
    march_incrc(q->box);
    if (march_sched_spawn_daemon_unpinned(ws_sendq_flusher, q)) return;
    march_decrc(q->box);
    atomic_fetch_sub_explicit(&q->refs, 1, memory_order_relaxed);   /* the box still holds one */
    pthread_mutex_lock(&q->mu);
    (void)ws_sendq_drain(q, NULL);
    pthread_mutex_unlock(&q->mu);
}

/* Encrypt the session's close_notify and throw it away, with any other
 * output it holds, and mute the session (mts_ws_mute), so nothing more is
 * sent on it: march_ws_tls_teardown skips its shutdown-and-send step for a
 * muted session (a second SSL_shutdown could queue an alert behind the cut
 * record). The session lock is taken here. noinline, for its buffer:
 * inlined, it would sit in march_ws_sock_done's frame while that parks in
 * the box's drain. */
__attribute__((noinline))
static void ws_tls_burn_close_notify(march_tls_session_t *s) {
    char junk[1024];
    mts_lock(s);
    mts_shutdown(s);
    while (mts_take_out(s, junk, sizeof junk) > 0) { }
    mts_unlock(s);
    mts_ws_mute(s);                 /* locks internally: after mts_unlock */
}

/* march_ws_sock_done, before the box's drain: close the box under the queue
 * mutex. The drain shuts the socket down when a use is in flight, and
 * march_ws_abort is one while it writes its Close frame; it closes the box
 * under this mutex and holds it until the frame is out. So the two are
 * ordered: abort closed first and its frame is written by the time we get the
 * mutex, or we did and abort does nothing. Holders only make non-blocking
 * writes, so this never waits for the peer. */
static void ws_sendq_close_box(ws_sendq_t *q, void *box) {
    pthread_mutex_lock(&q->mu);
    if (march_handle_close_hold(box)) march_handle_close_release(box);
    pthread_mutex_unlock(&q->mu);
}

/* march_ws_sock_done, after the box's drain: drop what is still queued.
 * The box's reference is not dropped here (march_ws_sock_done drops it, or
 * the box's destructor does when a use was stranded in flight). */
static void ws_sendq_teardown(ws_sendq_t *q) {
    pthread_mutex_lock(&q->mu);
    ws_sendq_fail_locked(q);
    /* wss://: the session reference goes now, drained or not (nothing
     * encrypts on a closed queue). If records were dropped or cut, burn the
     * close_notify here (encrypted, then discarded with any other pending
     * output) so march_ws_tls_teardown has nothing to send after them. */
    march_tls_session_t *s = q->sess;
    q->sess = NULL;
    if (s && q->tls_dirty) ws_tls_burn_close_notify(s);
    pthread_mutex_unlock(&q->mu);
    if (s) mts_free(s);
}

/* box_spare_free, for a WsSocket's box whose queue is still set: the
 * box's last reference is gone, so no use can reach the queue through it
 * any more (every use holds a box reference: the WsSocket's, a flusher's
 * own, or the entered stack's for a use a panic stranded). Drop the box's
 * queue reference; a flusher still running holds its own, so the queue is
 * freed by whichever of the two goes last. */
static void ws_box_spare_free(void *spare) {
    ws_sendq_unref((ws_sendq_t *)spare);
}

/* No queue (none could be made): write the frame directly on ws://. A
 * wss:// frame is refused: its only write path is the queue. */
static int ws_item_send_direct(int64_t v, ws_sendq_item *it) {
    if (WS_GEN(v) != 0) { ws_item_done(NULL, it, 0); return -1; }
    const char *p = it->s ? it->s->data : NULL;
    size_t pl = it->s ? (size_t)it->s->len : 0;
    int rc = ws_send_bufs(v, it->hdr, it->hdr_len, p, pl);
    ws_item_done(NULL, it, rc == 0);
    return rc;
}

/* Close a wss:// connection handed to a WebSocket: no operation starts
 * after mts_ws_close; shutdown(2) wakes any that is waiting on the socket;
 * the fd is closed only once none is touching it (bounded wait, 5 s). When
 * nothing is, a best-effort close_notify goes out, unless the send queue
 * muted the session (its stream was cut: nothing may follow). Runs after
 * march_ws_sock_done (see "WebSocket I/O over TLS"). The session is freed
 * when its last reference goes. A plain connection is just closed. */
/* Wait about a millisecond: park a green thread (march_sleep_ms), sleep an
 * OS thread. march_sleep_ms alone is no wait off the scheduler -- its park
 * returns at once, so a MARCH_WS_OS_THREADS=1 handler spun a core for up
 * to 5 s in the loop below. */
static void ws_pause_1ms(void) {
    if (march_sched_current()) { march_sleep_ms(1); return; }
    struct timespec ts = { 0, 1000000 };
    (void)nanosleep(&ts, NULL);
}

void march_ws_tls_teardown(int fd, march_tls_session_t *s) {
    if (s) {
        mts_registry_take(fd);
        mts_ws_close(s);
        if (mts_ws_fd_busy(s)) {
            shutdown(fd, SHUT_RDWR);
            for (int i = 0; i < 5000 && mts_ws_fd_busy(s); i++) ws_pause_1ms();
        } else if (!mts_ws_muted(s)) {
            mts_shutdown(s);                    /* best-effort close_notify */
            char out[4096];
            size_t n = mts_take_out(s, out, sizeof out);
            if (n > 0) (void)send(fd, out, n, MSG_DONTWAIT);
        }
        mts_free(s);
    }
    close(fd);
}

/* The 101 response for a WebSocket upgrade, sent on [v] (a WsSocket value).
 * Every upgrade path sends it before march_ws_sock_new makes the socket's
 * send queue, and it returns only once the whole response is written (or
 * the socket failed): on wss:// through ws_tls_send_all, so the queue's
 * first TLS record always follows the complete 101. */
void march_ws_send_101(int64_t v, const char *key, size_t key_len) {
    const char *magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    size_t magic_len = 36;
    if (key_len > 256) return;
    char concat[256 + 36];
    memcpy(concat, key, key_len);
    memcpy(concat + key_len, magic, magic_len);
    uint8_t hash[20];
    sha1((const uint8_t *)concat, key_len + magic_len, hash);
    char b64[32];
    base64_encode(hash, 20, b64, sizeof(b64));
    char resp[256];
    int n = snprintf(resp, sizeof(resp),
        "HTTP/1.1 101 Switching Protocols\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        "Sec-WebSocket-Accept: %s\r\n\r\n",
        b64);
    if (n > 0) (void)ws_send_bufs(v, resp, (size_t)n, NULL, 0);
}

/* XOR [n] bytes at [p] with the repeating 4-byte client mask, in place:
 * 64 then 16 bytes at a time with NEON (aarch64) or SSE2 (x86-64), then 8
 * at a time (SWAR, also the whole loop elsewhere), then bytewise. 16 and 8
 * are multiples of the key length, so each stage continues the key at
 * offset i % 4. */
static void ws_unmask(uint8_t *p, uint64_t n, const uint8_t mask[4]) {
    uint8_t mb[16];
    for (int k = 0; k < 16; k++) mb[k] = mask[k & 3];
    uint64_t i = 0;
#if defined(__ARM_NEON)
    uint8x16_t m = vld1q_u8(mb);
    for (; i + 64 <= n; i += 64) {
        uint8x16_t a = vld1q_u8(p + i),      b = vld1q_u8(p + i + 16);
        uint8x16_t c = vld1q_u8(p + i + 32), d = vld1q_u8(p + i + 48);
        vst1q_u8(p + i,      veorq_u8(a, m));
        vst1q_u8(p + i + 16, veorq_u8(b, m));
        vst1q_u8(p + i + 32, veorq_u8(c, m));
        vst1q_u8(p + i + 48, veorq_u8(d, m));
    }
    for (; i + 16 <= n; i += 16)
        vst1q_u8(p + i, veorq_u8(vld1q_u8(p + i), m));
#elif defined(__SSE2__)
    __m128i m = _mm_loadu_si128((const __m128i *)mb);
    for (; i + 64 <= n; i += 64) {
        __m128i a = _mm_loadu_si128((const __m128i *)(p + i));
        __m128i b = _mm_loadu_si128((const __m128i *)(p + i + 16));
        __m128i c = _mm_loadu_si128((const __m128i *)(p + i + 32));
        __m128i d = _mm_loadu_si128((const __m128i *)(p + i + 48));
        _mm_storeu_si128((__m128i *)(p + i),      _mm_xor_si128(a, m));
        _mm_storeu_si128((__m128i *)(p + i + 16), _mm_xor_si128(b, m));
        _mm_storeu_si128((__m128i *)(p + i + 32), _mm_xor_si128(c, m));
        _mm_storeu_si128((__m128i *)(p + i + 48), _mm_xor_si128(d, m));
    }
    for (; i + 16 <= n; i += 16)
        _mm_storeu_si128((__m128i *)(p + i),
                         _mm_xor_si128(_mm_loadu_si128((const __m128i *)(p + i)), m));
#endif
    uint64_t m8;
    memcpy(&m8, mb, 8);
    for (; i + 8 <= n; i += 8) {
        uint64_t w;
        memcpy(&w, p + i, 8);
        w ^= m8;
        memcpy(p + i, &w, 8);
    }
    for (; i < n; i++)
        p[i] ^= mask[i & 3];
}

/* WsFrame tag layout (matches March declaration order):
 *   TextFrame(String)   → tag 0, field[0] = String ptr
 *   BinaryFrame(String) → tag 1, field[0] = String ptr
 *   Ping                → tag 2, no fields
 *   Pong                → tag 3, no fields
 *   Close(Int, String)  → tag 4, field[0] = Int, field[1] = String ptr
 */

/* Largest message march_ws_recv accepts, one frame or reassembled. */
#define WS_MAX_MESSAGE (16 * 1024 * 1024)

/* Read one frame header (and its masking key).  [mid] is ws_recv_exact's:
 * 0 for the first frame of a read, 1 inside a message.  0 ok, -1 when the
 * peer is gone or the header breaks a limit (16 MiB a frame; a control
 * frame at most 125 bytes and never fragmented, RFC 6455 5.5). */
static int ws_read_header(int64_t sock, int mid, int *fin, int *opcode,
                          int *masked, uint64_t *len, uint8_t mask[4]) {
    uint8_t hdr2[2];
    if (ws_recv_exact(sock, hdr2, 2, mid) < 0) return -1;
    *fin    = (hdr2[0] >> 7) & 1;
    *opcode = hdr2[0] & 0x0F;
    *masked = (hdr2[1] >> 7) & 1;
    uint64_t payload_len = hdr2[1] & 0x7F;

    /* Extended payload length and masking key (clients always mask,
     * servers never do), read together in one call. */
    size_t ext_len = payload_len == 126 ? 2 : payload_len == 127 ? 8 : 0;
    size_t extra = ext_len + (*masked ? 4 : 0);
    uint8_t ext[12];
    if (extra > 0 && ws_recv_exact(sock, ext, extra, 1) < 0) return -1;
    if (ext_len == 2) {
        payload_len = ((uint64_t)ext[0] << 8) | ext[1];
    } else if (ext_len == 8) {
        payload_len = 0;
        for (int i = 0; i < 8; i++)
            payload_len = (payload_len << 8) | ext[i];
    }
    memset(mask, 0, 4);
    if (*masked) memcpy(mask, ext + ext_len, 4);

    if (payload_len > WS_MAX_MESSAGE) return -1;
    if (*opcode >= 0x8 && (payload_len > 125 || !*fin)) return -1;
    *len = payload_len;
    return 0;
}

static void *ws_close_frame(int64_t code, const char *reason) {
    void *r = march_alloc(16 + 16);
    *(int32_t *)((char *)r + 8) = 4;   /* tag = 4 (Close) */
    *(int64_t *)((char *)r + 16) = code;
    *(void **)((char *)r + 24) = march_string_lit(reason, (int64_t)strlen(reason));
    return r;
}

/* The rest of a fragmented text or binary message (RFC 6455 5.4) whose
 * first frame, [first_len] bytes with FIN clear, has just had its header
 * read: read that payload, then continuation frames (opcode 0) until one
 * has FIN set, and return the whole message as one TextFrame/BinaryFrame.
 * A Ping or Pong between the fragments is read and dropped; a Close ends
 * the read with that Close (the partial message is discarded). */
static void *ws_recv_fragmented(int64_t sock, int opcode, uint64_t first_len,
                                int masked, const uint8_t first_mask[4]) {
    uint8_t *msg = NULL, *part = NULL;
    uint64_t total = 0;
    uint64_t len = first_len;
    int fin = 0, op = opcode, m = masked;
    uint8_t mask[4];
    memcpy(mask, first_mask, 4);
    void *result = NULL;
    for (;;) {
        if (ws_recv_payload(sock, &part, len) < 0) goto gone;
        if (m && len > 0) ws_unmask(part, len, mask);
        if (op == 0x8) {
            int64_t code = 1000;
            const char *reason = "";
            size_t rlen = 0;
            if (len >= 2) {
                code = ((int64_t)part[0] << 8) | part[1];
                reason = (char *)part + 2;
                rlen = len - 2;
            }
            result = march_alloc(16 + 16);
            *(int32_t *)((char *)result + 8) = 4;
            *(int64_t *)((char *)result + 16) = code;
            *(void **)((char *)result + 24) = march_string_lit(reason, (int64_t)rlen);
            goto done;
        }
        if (op == 0x0 || op == opcode) {   /* the first frame, or a continuation */
            if (total + len > WS_MAX_MESSAGE) {
                result = ws_close_frame(1009, "message too big");
                goto done;
            }
            uint8_t *nm = realloc(msg, total + len + 1);
            if (!nm) goto gone;
            msg = nm;
            if (len > 0) memcpy(msg + total, part, len);
            total += len;
            if (fin) break;
        }
        /* op 0x9 / 0xA: a Ping or Pong between fragments, dropped. */
        free(part); part = NULL;
        if (ws_read_header(sock, 1, &fin, &op, &m, &len, mask) < 0) goto gone;
        if (op != 0x0 && op < 0x8) {
            result = ws_close_frame(1002, "expected a continuation frame");
            goto done;
        }
    }
    {
        march_string *str = (march_string *)march_string_alloc((int64_t)total);
        if (total > 0) memcpy(str->data, msg, total);
        ((uint8_t *)str->data)[total] = '\0';
        result = march_alloc(16 + 8);
        *(int32_t *)((char *)result + 8) = opcode == 0x1 ? 0 : 1;  /* Text / Binary */
        *(void **)((char *)result + 16) = str;
    }
done:
    free(part);
    free(msg);
    return result;
gone:
    free(part);
    free(msg);
    return ws_close_frame(1001, "going away");
}

void *march_ws_recv(int64_t fd) {
    int64_t sock = fd;                  /* a WsSocket value: see WS_FD */
    /* Declared before any `goto closed` so the cleanup free() at the label
       never sees an uninitialized pointer — the header/length/mask read
       failures below jump to `closed` before payload is otherwise set. */
    uint8_t *payload = NULL;

    int fin, opcode, masked;
    uint64_t payload_len;
    uint8_t mask[4];
    if (ws_read_header(sock, 0, &fin, &opcode, &masked, &payload_len, mask) < 0)
        goto closed;

    if ((opcode == 0x1 || opcode == 0x2) && !fin)
        return ws_recv_fragmented(sock, opcode, payload_len, masked, mask);

    /* A text or binary payload up to WS_PREALLOC_MAX is read straight into
     * the March string that carries it (no staging buffer, no second copy).
     * Anything larger, and every other opcode, is read by ws_recv_payload,
     * whose buffer grows only as bytes arrive; a large text/binary payload
     * is then copied into its string once. */
    march_string *str = NULL;
    uint8_t *dst;
    if ((opcode == 0x1 || opcode == 0x2) && payload_len <= WS_PREALLOC_MAX) {
        str = (march_string *)march_string_alloc((int64_t)payload_len);
        dst = (uint8_t *)str->data;
        if (payload_len > 0 && ws_recv_exact(sock, dst, payload_len, 1) < 0) {
            march_decrc(str);
            goto closed;
        }
    } else {
        /* On failure `closed:` frees payload. */
        if (ws_recv_payload(sock, &payload, payload_len) < 0) goto closed;
        dst = payload;
        if (opcode == 0x1 || opcode == 0x2) {
            str = (march_string *)march_string_alloc((int64_t)payload_len);
            memcpy(str->data, payload, payload_len);
            dst = (uint8_t *)str->data;
        }
    }
    if (masked && payload_len > 0) ws_unmask(dst, payload_len, mask);
    dst[payload_len] = '\0';

    void *result = NULL;
    switch (opcode) {
        case 0x1: {  /* Text */
            result = march_alloc(16 + 8);
            /* tag = 0 (TextFrame) */
            *(void **)((char *)result + 16) = str;
            break;
        }
        case 0x2: {  /* Binary */
            void *s = str;
            result = march_alloc(16 + 8);
            *(int32_t *)((char *)result + 8) = 1;  /* tag = 1 (BinaryFrame) */
            *(void **)((char *)result + 16) = s;
            break;
        }
        case 0x8: {  /* Close */
            int64_t code = 1000;
            const char *reason_cstr = "";
            size_t reason_len = 0;
            if (payload_len >= 2) {
                code = ((int64_t)payload[0] << 8) | payload[1];
                reason_cstr = (payload_len > 2) ? (char *)payload + 2 : "";
                reason_len  = (payload_len > 2) ? payload_len - 2 : 0;
            }
            void *reason_str = march_string_lit(reason_cstr, (int64_t)reason_len);
            result = march_alloc(16 + 16);
            *(int32_t *)((char *)result + 8) = 4;  /* tag = 4 (Close) */
            *(int64_t *)((char *)result + 16) = code;
            *(void **)((char *)result + 24) = reason_str;
            break;
        }
        case 0x9: {  /* Ping */
            result = march_alloc(16);
            *(int32_t *)((char *)result + 8) = 2;  /* tag = 2 (Ping) */
            break;
        }
        case 0xA: {  /* Pong */
            result = march_alloc(16);
            *(int32_t *)((char *)result + 8) = 3;  /* tag = 3 (Pong) */
            break;
        }
        default: {
            /* Unknown opcode — treat as close */
            result = march_alloc(16 + 16);
            *(int32_t *)((char *)result + 8) = 4;
            *(int64_t *)((char *)result + 16) = 1002;  /* protocol error */
            *(void **)((char *)result + 24) = march_string_lit("unknown opcode", 14);
            break;
        }
    }

    free(payload);
    return result;

closed:
    free(payload);
    /* Return Close(1001, "gone away") */
    {
        void *r = march_alloc(16 + 16);
        *(int32_t *)((char *)r + 8) = 4;
        *(int64_t *)((char *)r + 16) = 1001;
        *(void **)((char *)r + 24) = march_string_lit("going away", 10);
        return r;
    }
}

/* Send a WebSocket frame (server→client, unmasked) on the socket [box] /
 * [v] names (WebSocket.send_frame, inside a use of the box). Returns once
 * this frame is written or the socket failed; frames queued before it go
 * out first. */
void march_ws_send(void *box, int64_t v, void *frame) {
    if (!frame) return;
    ws_sendq_item *it = ws_item_new(frame);
    if (!it) return;
    ws_sendq_t *q = box ? WS_BOX_SENDQ(box) : NULL;
    if (!q) { (void)ws_item_send_direct(v, it); return; }
    ws_sendq_waiter w = { march_sched_current(), 0, 0 };
    it->waiter = &w;
    pthread_mutex_lock(&q->mu);
    if (q->closed || (q->tls && ws_item_seal_locked(q, it) < 0)) {
        if (!q->closed) { ws_sendq_fail_locked(q); q->tls_dirty = 1; }
        pthread_mutex_unlock(&q->mu);
        it->waiter = NULL;
        ws_item_done(NULL, it, 0);
        return;
    }
    if (q->tail) q->tail->next = it; else q->head = it;
    q->tail = it;
    q->queued_bytes += ws_item_len(it);
    if (!q->flushing) {
        /* We write it ourselves: no one to wake when it is done (a wake
         * would leave this green thread a stray permit). */
        w.proc = NULL;
        q->flushing = 1;
        int r = ws_sendq_drain(q, &w);
        pthread_mutex_unlock(&q->mu);
        if (r == 0) ws_sendq_hand_off(q);   /* ours is out, others remain */
        return;
    }
    /* A flusher is at work: it writes our frame in turn and marks it done. */
    while (!w.done) {
        if (w.proc) {
            pthread_mutex_unlock(&q->mu);
            march_sched_park_self();
            pthread_mutex_lock(&q->mu);
        } else {
            pthread_cond_wait(&q->cv, &q->mu);
        }
    }
    pthread_mutex_unlock(&q->mu);
}

/* Queue a WebSocket frame without parking (WebSocket.send_queued, inside a
 * use of the box). 1 when the frame was queued (possibly already written);
 * 0 when it was not: the queued bytes would pass MARCH_WS_SENDQ_MAX (a frame
 * larger than the cap is still taken when the queue is empty, or it could
 * never be sent), or the socket is closed or failed. */
int64_t march_ws_send_queued(void *box, int64_t v, void *frame) {
    if (!frame) return 0;
    ws_sendq_t *q = box ? WS_BOX_SENDQ(box) : NULL;
    ws_sendq_item *it = ws_item_new(frame);
    if (!it) return 0;
    if (!q) return ws_item_send_direct(v, it) == 0;
    size_t n = ws_item_len(it);   /* plaintext: the cap is checked before encrypting */
    pthread_mutex_lock(&q->mu);
    if (q->closed || (q->queued_bytes > 0 && q->queued_bytes + n > ws_sendq_max())) {
        pthread_mutex_unlock(&q->mu);
        ws_item_done(NULL, it, 0);
        return 0;
    }
    if (q->tls && ws_item_seal_locked(q, it) < 0) {
        ws_sendq_fail_locked(q);
        q->tls_dirty = 1;
        pthread_mutex_unlock(&q->mu);
        ws_item_done(NULL, it, 0);
        return 0;
    }
    if (q->tail) q->tail->next = it; else q->head = it;
    q->tail = it;
    q->queued_bytes += ws_item_len(it);
    int ok = 1, hand_off = 0;
    if (!q->flushing) {
        q->flushing = 1;
        int r = ws_sendq_write(q);
        if (r == 0) {
            hand_off = 1;                   /* keep [flushing] for the task */
        } else {
            if (r < 0) { ws_sendq_fail_locked(q); ok = 0; }
            q->flushing = 0;
        }
    }
    pthread_mutex_unlock(&q->mu);
    if (hand_off) ws_sendq_hand_off(q);
    return ok;
}

/* Test seam (test/native/ws_abort_race.c): when non-NULL, march_ws_abort calls
 * it with 0 after it entered the box, before the queue mutex, and with 1 once
 * it has closed the box, before the Close frame is written.  Lets a test run
 * the server's teardown in either window.  Never set in programs. */
void (*march_ws_abort_test_hook)(int stage) = NULL;

/* WebSocket.abort: end the connection now, from any task (a broadcaster
 * evicting a peer that stopped reading, typically).  1 when this call closed
 * the socket, 0 when it was closed already (an earlier abort, or the
 * server's teardown), in which case nothing happens.
 *
 *   1. Enter the box like any use, so the server's teardown
 *      (march_ws_sock_done -> close_drain) waits for us before the
 *      descriptor or the queue can go. Then take the queue mutex (so no
 *      writer is mid-sendmsg), and only then set CLOSED: every later enter
 *      fails, so recv/select/send_* on the socket return at once
 *      (Close(1001), Timeout, nothing sent, false). The order matters. A
 *      handler that sees CLOSED returns, and the drain that follows shuts
 *      the socket down to wake the uses in flight, ours included: with
 *      CLOSED set before the mutex was held, that shutdown could come before
 *      our write, and the peer got a bare EOF instead of the Close frame.
 *      march_ws_sock_done closes the box under this mutex too, before it
 *      drains, so whichever closes first is done with the socket (us) or
 *      makes the other do nothing (the teardown).
 *   2. Still under the queue mutex, the queued
 *      frames are dropped (send_frame waiters wake with "not sent") and the
 *      queue refuses more.  Then ONE non-blocking write of Close(code,
 *      reason): on ws:// unless the head frame was partly written (a Close
 *      after half a frame would corrupt the stream); on wss:// only when the
 *      queue was empty (any dropped record leaves a gap in the TLS stream,
 *      after which the peer could not decrypt the Close), encrypted under
 *      the queue mutex like any queued frame.  It is a best effort; a peer
 *      whose receive window is full does not get it.
 *   3. shutdown(SHUT_RDWR) + fd-wait cancel, still under the queue mutex:
 *      a task parked in recv, select, or a flusher parked on writability
 *      wakes now (the same wake-up the drain uses).  The cancel is forgotten
 *      by the teardown's drain.  The fd is still this connection's: we
 *      closed the box, so the teardown has not had the mutex yet and cannot
 *      have let the server close it.  A teardown whose drain gave up on us
 *      while we stalled before the mutex closed the box first, and then we
 *      touch nothing.
 *   4. The use ends; the server's own teardown closes the descriptor when
 *      the handler returns, exactly as for any other close. */
int64_t march_ws_abort(void *box, int64_t code, void *reason) {
    if (!box) return 0;
    int64_t v = march_handle_enter(box, MARCH_HANDLE_TCP);   /* takes a borrowed one too */
    if (v == -1) return 0;
    int fd = WS_FD(v);
    /* Read only after the enter: a teardown whose drain finished drops the
     * box's queue, and none can finish while we are in flight. */
    ws_sendq_t *q = WS_BOX_SENDQ(box);
    if (march_ws_abort_test_hook) march_ws_abort_test_hook(0);
    if (q) pthread_mutex_lock(&q->mu);
    if (!march_handle_close_hold(box)) {       /* closed meanwhile: not by us */
        if (q) pthread_mutex_unlock(&q->mu);
        march_handle_leave(box);
        return 0;
    }
    if (march_ws_abort_test_hook) march_ws_abort_test_hook(1);
    if (q) {
        int was_closed = q->closed;
        int partial = q->head && q->head->off > 0;
        int empty = q->head == NULL;
        ws_sendq_fail_locked(q);
        if (!was_closed && (q->tls ? empty : !partial)) {
            march_string *r = (march_string *)reason;
            size_t rl = ws_close_reason_len(r);     /* control frame payload <= 125 */
            uint8_t buf[2 + 2 + 123];
            uint16_t c = ws_abort_close_code(code);
            buf[0] = 0x88;                           /* FIN + Close */
            buf[1] = (uint8_t)(2 + rl);
            buf[2] = (uint8_t)(c >> 8);
            buf[3] = (uint8_t)(c & 0xFF);
            if (rl) memcpy(buf + 4, r->data, rl);
            int flags = MSG_DONTWAIT;
#if defined(MSG_NOSIGNAL)
            flags |= MSG_NOSIGNAL;
#endif
            const void *out = buf;
            size_t outn = 4 + rl;
            uint8_t *ct = NULL;
            if (q->tls) {
                /* Encrypt it like a queued frame (q->mu, then the session
                 * lock), with any output the session already held first. */
                march_tls_session_t *s = q->sess;
                mts_lock(s);
                int ok = mts_write(s, buf, outn) == 0;
                size_t n = ok ? mts_out_len(s) : 0;
                ct = n ? malloc(n) : NULL;
                outn = ct ? mts_take_out(s, ct, n) : 0;
                mts_unlock(s);
                out = ct;
            }
            ssize_t w = -1;
            /* Unmasked: MSG_DONTWAIT cannot block (march_preempt.h, "Exempt"). */
            if (outn > 0) w = send(fd, out, outn, flags);
            /* wss://: a Close record not written whole is a cut record;
             * march_ws_tls_teardown must send nothing after it. */
            if (q->tls && (w < 0 || (size_t)w != outn)) q->tls_dirty = 1;
            free(ct);
        }
        if (fd >= 0) {
            (void)shutdown(fd, SHUT_RDWR);
            march_handle_cancel_fd_waits(fd);
        }
        pthread_mutex_unlock(&q->mu);
    } else if (fd >= 0) {
        /* No queue (its allocation failed), so no Close frame to lose: the
         * use in flight alone keeps the descriptor open here. */
        (void)shutdown(fd, SHUT_RDWR);
        march_handle_cancel_fd_waits(fd);
    }
    march_handle_close_release(box);
    march_handle_leave(box);
    return 1;
}

/* Select on WebSocket fd and optional actor notification pipe.
 * SelectResult(a) tag layout:
 *   WsData(WsFrame)  → tag 0, field[0] = WsFrame ptr
 *   ActorMsg(a)      → tag 1, field[0] = message ptr
 *   Timeout          → tag 2, no fields
 */
void *march_ws_select(int64_t socket_fd, void *pipe_rd, int64_t timeout_ms) {
    int ws_fd = WS_FD(socket_fd);

    /* pipe_rd is an int64 field inside a March heap object, or NULL */
    int pipe_fd = -1;
    if (pipe_rd) {
        /* pipe_rd is a march_string wrapping an Int, or directly an Int heap obj.
         * For now we treat it as a pointer to a heap object whose first int64 field
         * (at offset 16) holds the pipe file descriptor. */
        pipe_fd = (int)(*(int64_t *)((char *)pipe_rd + 16));
    }

    /* Park until either fd is readable (march_sched_wait_fds) instead of
     * holding the scheduler thread in select(); the readiness is a hint, so
     * which fd actually has data is then confirmed with a zero-timeout poll. */
    int fds[2] = { ws_fd, pipe_fd >= 0 ? pipe_fd : ws_fd };
    int64_t deadline = timeout_ms > 0 ? march_now_ms() + timeout_ms : 0;
    int pipe_ready = 0, ws_ready = 0;
    /* wss://: bytes the session already holds raise no socket readiness, and
     * a session that is gone reads as ready so the recv below reports the
     * close. The session stays counted as touching the fd while we wait. */
    march_tls_session_t *wss = NULL;
    if (WS_GEN(socket_fd) != 0) {
        wss = ws_session_begin(socket_fd);
        if (!wss) ws_ready = 1;
        else {
            mts_lock(wss);
            ws_ready = mts_has_input(wss);
            mts_unlock(wss);
        }
    }
    for (; !ws_ready;) {
        int w = march_sched_wait_fds(fds, pipe_fd >= 0 ? 2 : 1, deadline);
        if (w <= 0) {
            /* Timeout, or an error: both were "Timeout" before. */
            if (wss) ws_session_done(wss);
            void *t = march_alloc(16);
            *(int32_t *)((char *)t + 8) = 2;
            return t;
        }
        struct pollfd pfds[2] = { { ws_fd, POLLIN, 0 }, { pipe_fd, POLLIN, 0 } };
        int prc;
        /* march_errno_now(): the wait above parked (march_scheduler.h). */
        do { prc = poll(pfds, pipe_fd >= 0 ? 2 : 1, 0); } while (prc < 0 && march_errno_now() == EINTR);
        ws_ready   = prc > 0 && pfds[0].revents != 0;
        pipe_ready = prc > 0 && pipe_fd >= 0 && pfds[1].revents != 0;
        if (ws_ready || pipe_ready) break;
        if (deadline > 0 && march_now_ms() >= deadline) {
            if (wss) ws_session_done(wss);
            void *t = march_alloc(16);
            *(int32_t *)((char *)t + 8) = 2;
            return t;
        }
        /* stale hint: wait again */
    }

    if (wss) ws_session_done(wss);

    /* Check actor pipe first (prioritise actor messages) */
    if (pipe_ready) {
        /* Drain one byte from the notification pipe */
        uint8_t dummy;
        recv(pipe_fd, &dummy, 1, 0);
        /* Return ActorMsg — the caller is responsible for reading the mailbox.
         * We return a placeholder Unit value as the message. */
        void *msg = march_alloc(16);  /* Unit */
        void *res = march_alloc(16 + 8);
        *(int32_t *)((char *)res + 8) = 1;  /* tag = 1 (ActorMsg) */
        *(void **)((char *)res + 16) = msg;
        return res;
    }

    /* WebSocket data available */
    if (ws_ready) {
        void *ws_frame = march_ws_recv(socket_fd);
        void *res = march_alloc(16 + 8);
        /* tag = 0 (WsData) */
        *(void **)((char *)res + 16) = ws_frame;
        return res;
    }

    /* Shouldn't reach here, but return Timeout as a safe fallback */
    void *t = march_alloc(16);
    *(int32_t *)((char *)t + 8) = 2;
    return t;
}

/* ── HTTP client builtins ─────────────────────────────────────────────── */

/* ── Outgoing-request field checks ─────────────────────────────────────
 * A CR, LF, space or other control byte in the method, host, path, query or
 * a header of an outgoing request ends the request line or a header early
 * and smuggles a second, pipelined request.  These mirror
 * lib/eval/http_request_check.ml byte for byte, error text included
 * (test_http_serialize_injection_parity runs one program through both):
 *   method, header name   a non-empty RFC 9110 token (tchar)
 *   host                  no control byte, space or DEL
 *   path, query           RFC 3986 characters (unreserved, sub-delims,
 *                         ":@/?") and well-formed %HH escapes only
 *   header value          VCHAR, obs-text, SP, HTAB (no CR/LF/NUL/CTL)
 * Each returns NULL when the field is acceptable, else a fresh Err(msg). */
#define MARCH_HTTP_REJECT "http request rejected: "

static void *http_reject_byte(const char *field, const march_string *s, int64_t i) {
    char msg[128];
    snprintf(msg, sizeof msg, MARCH_HTTP_REJECT "%s contains byte 0x%02x at offset %lld",
             field, (unsigned)(unsigned char)s->data[i], (long long)i);
    return make_err(msg);
}

static int http_is_tchar(unsigned char c) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))
        return 1;
    return c != 0 && strchr("!#$%&'*+-.^_`|~", c) != NULL;
}

static void *http_check_token(const char *field, const march_string *s) {
    if (!s || s->len == 0) {
        char msg[96];
        snprintf(msg, sizeof msg, MARCH_HTTP_REJECT "empty %s", field);
        return make_err(msg);
    }
    for (int64_t i = 0; i < s->len; i++)
        if (!http_is_tchar((unsigned char)s->data[i])) return http_reject_byte(field, s, i);
    return NULL;
}

static void *http_check_host(const march_string *s) {
    if (!s) return NULL;
    for (int64_t i = 0; i < s->len; i++) {
        unsigned char c = (unsigned char)s->data[i];
        if (c <= ' ' || c == 0x7f) return http_reject_byte("host", s, i);
    }
    return NULL;
}

static void *http_check_header_value(const march_string *s) {
    if (!s) return NULL;
    for (int64_t i = 0; i < s->len; i++) {
        unsigned char c = (unsigned char)s->data[i];
        if (!(c == '\t' || (c >= ' ' && c != 0x7f))) return http_reject_byte("header value", s, i);
    }
    return NULL;
}

static int http_is_hex(unsigned char c) {
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}

static int http_is_target_char(unsigned char c) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))
        return 1;
    return c != 0 && strchr("-._~!$&'()*+,;=:@/?", c) != NULL;
}

/* field is "path" or "query"; the same character set serves both. */
static void *http_check_target(const char *field, const march_string *s) {
    if (!s) return NULL;
    int64_t n = s->len;
    for (int64_t i = 0; i < n; ) {
        unsigned char c = (unsigned char)s->data[i];
        if (c == '%') {
            if (i + 2 < n && http_is_hex((unsigned char)s->data[i + 1])
                          && http_is_hex((unsigned char)s->data[i + 2])) { i += 3; continue; }
            char msg[128];
            snprintf(msg, sizeof msg, MARCH_HTTP_REJECT "%s has a malformed %%-escape at offset %lld",
                     field, (long long)i);
            return make_err(msg);
        }
        if (!http_is_target_char(c)) return http_reject_byte(field, s, i);
        i++;
    }
    return NULL;
}

static int http_is_host_header(const march_string *n) {
    return n->len == 4 && strncasecmp(n->data, "host", 4) == 0;
}

/* Serialize an HTTP request.
 * http_serialize_request(method, host, path, query, headers, body)
 *   -> Result(String, String)
 * query is an Option(String), a nullable march_string* at the C ABI (NULL is
 * None).  headers is a March List(Header), the layout
 * march_http_serialize_response reads.  Err(reason) when a field fails the
 * checks above; nothing is built in that case.  The output matches the
 * interpreter's (lib/eval/eval_builtins.ml): one Host line, from the user's
 * first Host header or else [host] (two are an invalid request, RFC 9112
 * section 3.2), then the user's other headers in order,
 * and Content-Length only for a non-empty body. */
void *march_http_serialize_request(void *method_ptr, void *host_ptr, void *path_ptr,
                                    void *query_ptr, void *headers_ptr, void *body_ptr) {
    march_string *method  = (march_string *)method_ptr;
    march_string *host    = (march_string *)host_ptr;
    march_string *path    = (march_string *)path_ptr;
    march_string *query   = (march_string *)query_ptr;
    march_string *body    = (march_string *)body_ptr;

    void *err;
    if ((err = http_check_token("method", method))) return err;
    if ((err = http_check_host(host))) return err;
    if ((err = http_check_target("path", path))) return err;
    if ((err = http_check_target("query", query))) return err;
    for (void *cur = headers_ptr; cur && *(int32_t *)((char *)cur + 8) != 0;
         cur = *(void **)((char *)cur + 24)) {
        void *hdr = *(void **)((char *)cur + 16);
        if ((err = http_check_token("header name", *(march_string **)((char *)hdr + 16)))) return err;
        if ((err = http_check_header_value(*(march_string **)((char *)hdr + 24)))) return err;
    }

    size_t cap = 256;
    char *buf = malloc(cap);
    if (!buf) return make_err("http_serialize_request: out of memory");
    size_t len = 0;

#define REQ_APPEND(s, n) do { \
    size_t _n = (size_t)(n); \
    while (len + _n + 1 > cap) { cap *= 2; char *nb = realloc(buf, cap); \
        if (!nb) { free(buf); return make_err("http_serialize_request: out of memory"); } buf = nb; } \
    memcpy(buf + len, (s), _n); len += _n; \
} while (0)
#define REQ_APPEND_MS(ms) do { if (ms) REQ_APPEND((ms)->data, (ms)->len); } while (0)
#define REQ_APPEND_C(cs) REQ_APPEND((cs), strlen(cs))

    REQ_APPEND_MS(method);
    REQ_APPEND_C(" ");
    REQ_APPEND_MS(path);
    if (query) { REQ_APPEND_C("?"); REQ_APPEND_MS(query); }
    REQ_APPEND_C(" HTTP/1.1\r\nHost: ");
    for (void *cur = headers_ptr; cur && *(int32_t *)((char *)cur + 8) != 0;
         cur = *(void **)((char *)cur + 24)) {
        void *hdr = *(void **)((char *)cur + 16);
        if (http_is_host_header(*(march_string **)((char *)hdr + 16))) {
            host = *(march_string **)((char *)hdr + 24);
            break;
        }
    }
    REQ_APPEND_MS(host);
    REQ_APPEND_C("\r\n");
    for (void *cur = headers_ptr; cur && *(int32_t *)((char *)cur + 8) != 0;
         cur = *(void **)((char *)cur + 24)) {
        void *hdr = *(void **)((char *)cur + 16);
        march_string *hn = *(march_string **)((char *)hdr + 16);
        march_string *hv = *(march_string **)((char *)hdr + 24);
        if (http_is_host_header(hn)) continue;
        /* An outgoing request gets the same rule: a header that would
         * break its line is dropped, not sent. */
        if (!march_http_field_ok(hn->data, (size_t)hn->len, hv->data, (size_t)hv->len))
            continue;
        REQ_APPEND_MS(*(march_string **)((char *)hdr + 16));
        REQ_APPEND_C(": ");
        REQ_APPEND_MS(*(march_string **)((char *)hdr + 24));
        REQ_APPEND_C("\r\n");
    }
    if (body && body->len > 0) {
        char cl[48];
        int cl_len = snprintf(cl, sizeof cl, "Content-Length: %lld\r\n", (long long)body->len);
        REQ_APPEND(cl, cl_len);
    }
    REQ_APPEND_C("\r\n");
    REQ_APPEND_MS(body);
#undef REQ_APPEND
#undef REQ_APPEND_MS
#undef REQ_APPEND_C

    void *result = march_string_lit(buf, (int64_t)len);
    free(buf);
    return make_ok(result);
}

/* OCaml's String.trim whitespace: ' ', '\f', '\n', '\r', '\t'. */
static int http_resp_ws(char c) {
    return c == ' ' || c == '\f' || c == '\n' || c == '\r' || c == '\t';
}

/* Trim [*b, *e) in place by the String.trim rule. */
static void http_resp_trim(const char **b, const char **e) {
    while (*b < *e && http_resp_ws(**b)) (*b)++;
    while (*e > *b && http_resp_ws((*e)[-1])) (*e)--;
}

/* Err("<prefix><bytes>") without going through a NUL-terminated buffer, so a
 * line holding a NUL byte is reported whole. */
static void *http_resp_err(const char *prefix, const char *b, size_t n) {
    size_t pn = strlen(prefix);
    char *buf = malloc(pn + n + 1);
    if (!buf) return make_err("http_parse_response: out of memory");
    memcpy(buf, prefix, pn);
    memcpy(buf + pn, b, n);
    void *s = march_string_lit(buf, (int64_t)(pn + n));
    free(buf);
    void *r = march_alloc(16 + 8);
    *(int32_t *)((char *)r + 8) = 1;          /* tag = 1 (Err) */
    *(void **)((char *)r + 16) = s;
    return r;
}

/* Parse a raw HTTP response string.
 *   http_parse_response(raw) -> Result((Int, List(Header), String), String)
 *
 * This must give what the interpreter gives (lib/eval/eval_builtins.ml,
 * "http_parse_response"), byte for byte:
 *   - the head ends at the first "\r\n\r\n" (the whole input if there is
 *     none); the body is everything after it;
 *   - the head is split on '\n'; the first line, trimmed and split on single
 *     spaces, must have a second field, and that field must be a number, else
 *     Err("bad status line: <first line>") / Err("bad status code: <field>").
 *     An empty input is therefore an Err, so a connection closed before a
 *     byte arrived is a parse error, not a 200;
 *   - every later line with a ':' is a Header(name, value), both trimmed, in
 *     order; a line without one is skipped.
 * The status is stored as a tagged Int ((n << 1) | 1), the representation
 * compiled code reads from a tuple field. Until 2026-11-15 it was stored raw,
 * so every odd status read as (n - 1) / 2 (a 401 passed as a 200), the header
 * list was always Nil and an empty response parsed as 200
 * (specs/progress/2026-11-11-http-compiled-response-parse-status-and-headers.md). */
void *march_http_parse_response(void *raw_ptr) {
    if (!raw_ptr) return make_err("http_parse_response: null input");
    march_string *raw = (march_string *)raw_ptr;
    const char *data = raw->data;
    size_t len = (size_t)raw->len;

    size_t head_end = len;
    for (size_t i = 0; i + 3 < len; i++) {
        if (data[i] == '\r' && data[i + 1] == '\n' && data[i + 2] == '\r' && data[i + 3] == '\n') {
            head_end = i;
            break;
        }
    }
    /* First line of the head. */
    const char *line_b = data;
    const char *head_e = data + head_end;
    const char *line_e = memchr(line_b, '\n', head_end);
    if (!line_e) line_e = head_e;

    const char *tb = line_b, *te = line_e;
    http_resp_trim(&tb, &te);
    /* Second field of a split on single spaces. */
    const char *sp = memchr(tb, ' ', (size_t)(te - tb));
    if (!sp) {
        return http_resp_err("bad status line: ", line_b, (size_t)(line_e - line_b));
    }
    const char *cb = sp + 1;
    const char *ce = memchr(cb, ' ', (size_t)(te - cb));
    if (!ce) ce = te;
    /* A plain decimal number, optionally signed, that fits an Int. */
    int64_t code = 0;
    int ok = 0;
    {
        const char *q = cb;
        int neg = 0;
        if (q < ce && (*q == '-' || *q == '+')) { neg = (*q == '-'); q++; }
        if (q < ce) ok = 1;
        for (; q < ce; q++) {
            if (*q < '0' || *q > '9' || code > (INT64_MAX / 4 - 9) / 10) { ok = 0; break; }
            code = code * 10 + (*q - '0');
        }
        if (neg) code = -code;
    }
    if (!ok) {
        return http_resp_err("bad status code: ", cb, (size_t)(ce - cb));
    }

    /* Header lines, collected in order, then consed back to front. */
    size_t cap = 16, n = 0;
    void **hdrs = malloc(cap * sizeof *hdrs);
    if (!hdrs) return make_err("http_parse_response: out of memory");
    const char *cur = line_e < head_e ? line_e + 1 : head_e;
    while (cur < head_e) {
        const char *le = memchr(cur, '\n', (size_t)(head_e - cur));
        if (!le) le = head_e;
        const char *b = cur, *e = le;
        http_resp_trim(&b, &e);
        const char *colon = b < e ? memchr(b, ':', (size_t)(e - b)) : NULL;
        if (colon) {
            const char *nb = b, *ne = colon, *vb = colon + 1, *ve = e;
            http_resp_trim(&nb, &ne);
            http_resp_trim(&vb, &ve);
            if (n == cap) {
                cap *= 2;
                void **nh = realloc(hdrs, cap * sizeof *hdrs);
                if (!nh) {
                    free(hdrs);   /* out of memory: the built headers leak */
                    return make_err("http_parse_response: out of memory");
                }
                hdrs = nh;
            }
            hdrs[n++] = make_header(march_string_lit(nb, (int64_t)(ne - nb)),
                                    march_string_lit(vb, (int64_t)(ve - vb)));
        }
        cur = le < head_e ? le + 1 : head_e;
    }
    void *list = make_nil();
    while (n > 0) list = make_cons(hdrs[--n], list);
    free(hdrs);
    void *body_str = head_end + 4 <= len
        ? march_string_lit(data + head_end + 4, (int64_t)(len - head_end - 4))
        : march_string_lit("", 0);

    void *tup = march_alloc(16 + 3 * 8);   /* tuple, tag 0 */
    *(int64_t *)((char *)tup + 16) = (code << 1) | 1;
    *(void **)((char *)tup + 24)   = list;
    *(void **)((char *)tup + 32)   = body_str;
    return make_ok(tup);
}

/* http_fetch / http_fetch_available — native stubs for the JS-only fetch
 * path.  stdlib/http_transport.march calls both builtins unqualified;
 * http_fetch_available() is false on native, so request_via_fetch/http_fetch
 * are dead code there and native requests go through the tcp_* socket path.
 *
 * The C symbols are march_http_fetch / march_http_fetch_available, each with
 * an explicit row and declare in lib/tir/llvm_builtins.ml.  Until 2026-09-26
 * they were the UNPREFIXED `http_fetch` / `http_fetch_available`, linked only
 * through mangle_extern's identity fallthrough with a declare synthesized from
 * the call site's March types
 * (specs/progress/2026-09-26-same-named-builtin-abi-audit.md).
 *
 * The Bool result is the raw-i64 Bool ABI (0/1 — `Tir.TBool -> "i64"`), NOT
 * the tagged-immediate `(v<<1)|1` used for erased/boxed values.  http_fetch
 * only reads its four String arguments (borrowed, lib/tir/borrow.ml). */
int64_t march_http_fetch_available(void) {
    return 0;
}

void *march_http_fetch(void *method, void *url, void *header_block, void *body) {
    (void)method; (void)url; (void)header_block; (void)body;
    static const char msg[] =
        "http_fetch: not available on native builds; guarded by "
        "http_fetch_available() at the March call site";
    void *s = march_string_lit(msg, (int64_t)(sizeof(msg) - 1));
    void *r = march_alloc(24);
    ((march_hdr *)r)->tag = 1; /* Err */
    *(void **)((char *)r + 16) = s;
    return r;
}
