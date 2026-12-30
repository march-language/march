/* runtime/march_http_evloop.c — kqueue/epoll event-loop HTTP server.
 *
 * Replaces the thread-per-connection + mutex work-queue model with a fixed
 * pool of event-loop threads (one per CPU core).  Each thread owns its own
 * kqueue/epoll instance and a private SO_REUSEPORT listener fd, so there is
 * zero cross-thread synchronization on the hot path.
 *
 * Architecture:
 *
 *   port 8080 (SO_REUSEPORT)
 *       │
 *       ├── Thread 0:  kqueue/epoll  →  accept + recv + pipeline + send
 *       ├── Thread 1:  kqueue/epoll  →  accept + recv + pipeline + send
 *       └── ...
 *       └── Thread N:  kqueue/epoll  →  accept + recv + pipeline + send
 *
 * The March pipeline (Conn → Conn) is called synchronously inline — no
 * async/await or coroutines needed.
 */

#include "march_http_io.h"
#include "march_http_internal.h"
#include "march_http.h"
#include "march_http_parse_simd.h"
#include "march_http_response.h"
#include "march_scheduler.h"   /* march_sched_run_on_sched_stack, loop hosts */
#include "march_reclaim.h"     /* the loop thread is a quiescent-state reader */
#include "march_https.h"       /* g_march_https: phase timeouts, plain listener */
#define MARCH_TLS_VIA_OPS       /* TLS through g_march_tls_ops: see march_tls_ops.h */
#include "march_h3_ops.h"
#include "march_tls_ops.h"      /* per-connection TLS, the fd -> session registry */
#include "march_h2_conn.h"      /* the HTTP/2 connection engine */
#include "march_http_mux.h"     /* jobs of HTTP/2 and HTTP/3 connections */

#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <string.h>
#include <strings.h>
#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <assert.h>
#include <time.h>
#include <poll.h>

/* ── WebSocket handlers: green threads (default) or OS threads ───────── */
/*
 * After the 101, an upgraded connection's handler (a March closure,
 * WsSocket -> Unit) runs until the client goes away -- for a live site,
 * hours.  It used to get a detached OS thread of its own, which capped a
 * server at the OS thread limit (9187 WebSockets on macOS,
 * kern.num_taskthreads 9216) at ~90-215 KB RSS each.  It now runs on a green
 * thread (march_sched_spawn): a lazily grown stack (4 KiB to start, 1 MiB at
 * most), parked on its socket by march_sched_wait_fd when it waits for a
 * frame or for room to send, so a parked WebSocket costs no OS thread.
 *
 * MARCH_WS_OS_THREADS=1 keeps the OS-thread path (read once).
 *
 * march_ws_spawn_handler takes over the fd, the TLS session (wss://), one
 * reference to the closure and the malloc'd Sec-WebSocket-Key; the handler
 * sends the 101, runs the closure, then closes the connection
 * (march_ws_sock_done, march_ws_tls_teardown).
 */

typedef struct ws_upgrade_arg {
    int                  fd;
    march_tls_session_t *tls;          /* NULL for plain */
    int64_t              ws_value;     /* the WsSocket Int (march_ws_sock_value) */
    void                *ws_closure;   /* March closure: WsSocket -> Unit */
    char                *key;          /* Sec-WebSocket-Key */
    size_t               key_len;
    /* Green path: the live-handler list (ws_live_*), so a stopping server
     * can wake every handler parked on its socket. */
    struct ws_upgrade_arg *live_prev, *live_next;
} ws_upgrade_arg_t;

int march_ws_os_threads(void) {
    static _Atomic int cached = -1;
    int v = atomic_load_explicit(&cached, memory_order_relaxed);
    if (v < 0) {
        const char *e = getenv("MARCH_WS_OS_THREADS");
        v = (e && strcmp(e, "1") == 0) ? 1 : 0;
        atomic_store_explicit(&cached, v, memory_order_relaxed);
    }
    return v;
}

/* Green WebSocket handlers still running.  Each handler is a non-daemon
 * green thread, so a program whose main returned (the server stopped) does
 * not exit until they end (the scheduler waits for every non-daemon proc;
 * the old detached OS threads simply died at exit).  march_ws_wake_all,
 * called when a server stops, shuts every one's socket down so its recv
 * fails and the handler returns.
 * A handler leaves the list before its fd is closed, under the lock, so the
 * shutdown never reaches a reused descriptor number. */
static pthread_mutex_t   g_ws_live_mu   = PTHREAD_MUTEX_INITIALIZER;
static ws_upgrade_arg_t *g_ws_live_head = NULL;

static void ws_live_add(ws_upgrade_arg_t *a) {
    pthread_mutex_lock(&g_ws_live_mu);
    a->live_prev = NULL;
    a->live_next = g_ws_live_head;
    if (g_ws_live_head) g_ws_live_head->live_prev = a;
    g_ws_live_head = a;
    pthread_mutex_unlock(&g_ws_live_mu);
}

static void ws_live_remove(ws_upgrade_arg_t *a) {
    pthread_mutex_lock(&g_ws_live_mu);
    if (a->live_prev) a->live_prev->live_next = a->live_next;
    else g_ws_live_head = a->live_next;
    if (a->live_next) a->live_next->live_prev = a->live_prev;
    pthread_mutex_unlock(&g_ws_live_mu);
}

void march_ws_wake_all(void) {
    pthread_mutex_lock(&g_ws_live_mu);
    /* shutdown(2) alone fires the fd's kqueue/epoll registration, so a
     * handler parked in march_sched_wait_fd wakes and its recv reads EOF.
     * (Not march_sched_fdwait_cancel: its flag is sticky until a drain or
     * accept forgets it, and wake_all closes nothing itself.) */
    for (ws_upgrade_arg_t *a = g_ws_live_head; a; a = a->live_next)
        (void)shutdown(a->fd, SHUT_RDWR);
    pthread_mutex_unlock(&g_ws_live_mu);
}

/* Run the closure; on the green path a panic in it ends this handler, not
 * the process: the proc's crash_jmp catches it, as for a supervised actor
 * (march_panic).  Limits of that isolation:
 *  - A catcher inside the handler (try_call, try_finally) still gets the
 *    panic first; catchers are per green thread (march_proc.catch_top), so
 *    another thread's catcher never does.  Under the --test harness
 *    (march_test_in_test, process-global) the harness's jmp_buf wins.
 *  - The longjmp skips the handler's releases, so what it held leaks.
 *  - March code sees no Close frame and nothing after the handler runs:
 *    cleanup a framework does when the handler RETURNS (a connection-count
 *    release, a presence leave) does not happen for a panicked handler.
 *    The socket itself is closed by the caller as usual.
 *  - A panic in a task the handler spawned, or on the OS-thread path
 *    (MARCH_WS_OS_THREADS=1), still exits the process. */
static void ws_run_closure(void *ws_closure, void *ws_sock) {
    march_proc *self = march_sched_current();
    if (!self) { call_closure1(ws_closure, ws_sock); return; }
    void *frame_mark = march_frame_mark();
    march_cap_mark_t auth_mark = march_cap_mark();
    jmp_buf jb;
    jmp_buf *saved_crash = self->crash_jmp;
    self->crash_jmp = &jb;
    if (_setjmp(jb) == 0) {
        call_closure1(ws_closure, ws_sock);
    } else {
        march_frame_unwind(frame_mark);
        march_cap_unwind(auth_mark);
        const char *m = self->crash_message ? self->crash_message : "panic";
        size_t mlen = self->crash_message ? self->crash_message_len : 5;
        fprintf(stderr, "march: WebSocket handler panicked: %.*s "
                        "(connection closed; the server carries on)\n",
                (int)(mlen > 500 ? 500 : mlen), m);
        free(self->crash_message);
        self->crash_message = NULL;
        self->crash_message_len = 0;
    }
    self->crash_jmp = saved_crash;
}

/* Send the 101 and run the handler; the caller closes the connection.
 * Shared by both paths. */
static void ws_handler_body(ws_upgrade_arg_t *a) {
    march_ws_send_101(a->ws_value, a->key, a->key_len);
    free(a->key);
    a->key = NULL;

    void *ws_box;
    void *ws_sock = march_ws_sock_new(a->ws_value, &ws_box);
    ws_run_closure(a->ws_closure, ws_sock);
    march_ws_sock_done(ws_box);
}

/* Green-thread entry.  The fd stays non-blocking: every WebSocket read and
 * write tries MSG_DONTWAIT first and parks this green thread on EAGAIN
 * (march_sched_wait_fd).  No march_rc_set_thread_concurrent: a scheduler
 * thread already takes the atomic path for "local" refcounts
 * (march_sched_in_scheduler), and the flag is per OS thread -- set from a
 * green thread it would stick to whichever scheduler thread ran it. */
static void ws_handler_task(void *arg) {
    ws_upgrade_arg_t *a = (ws_upgrade_arg_t *)arg;
    ws_handler_body(a);
    ws_live_remove(a);                 /* before the fd number can be reused */
    march_ws_tls_teardown(a->fd, a->tls);
    free(a);
}

/* OS-thread entry (MARCH_WS_OS_THREADS=1): the old path, unchanged. */
static void *ws_handler_thread(void *arg) {
    ws_upgrade_arg_t *a = (ws_upgrade_arg_t *)arg;

    /* This OS thread runs compiled March code outside the scheduler — force
     * atomic "local" refcounts so it doesn't race shared closures/constants. */
    march_rc_set_thread_concurrent(1);

    /* Cleared to blocking, as this path always did, but only until
     * march_ws_sock_new: its send queue (ws_sendq_new) makes the fd
     * non-blocking again, ws:// and wss:// alike (macOS ignores MSG_DONTWAIT
     * on a blocking socket's sendmsg). WebSocket I/O sends and receives
     * with MSG_DONTWAIT and waits in march_sched_wait_fd, which off the
     * scheduler is a plain poll(). */
    int flags = fcntl(a->fd, F_GETFL, 0);
    if (flags >= 0) fcntl(a->fd, F_SETFL, flags & ~O_NONBLOCK);

    ws_handler_body(a);
    march_ws_tls_teardown(a->fd, a->tls);
    free(a);
    return NULL;
}

int march_ws_spawn_handler(int fd, march_tls_session_t *tls, void *ws_closure,
                           char *key, size_t key_len) {
    ws_upgrade_arg_t *targ = calloc(1, sizeof(*targ));
    if (!targ) return -1;
    targ->fd         = fd;
    targ->tls        = tls;
    targ->ws_value   = march_ws_sock_value(fd, tls);
    targ->ws_closure = ws_closure;
    targ->key        = key;
    targ->key_len    = key_len;
    if (!march_ws_os_threads()) {
        /* march_sched_spawn may be called from a thread that is not a
         * scheduler (this event-loop thread, a pool worker): it then pushes
         * onto the global run queue under its mutex and wakes an idle
         * scheduler, and gives the proc the schedulers' signal mask
         * (sched_spawn_common). */
        ws_live_add(targ);
        if (march_sched_spawn(ws_handler_task, targ)) return 0;
        ws_live_remove(targ);
    } else {
        pthread_t tid;
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        int rc = pthread_create(&tid, &attr, ws_handler_thread, targ);
        pthread_attr_destroy(&attr);
        if (rc == 0) return 0;
    }
    free(targ);
    return -1;
}

/* ── Platform event API selection ─────────────────────────────────────── */

#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
#  include <sys/event.h>
#  define EVLOOP_USE_KQUEUE 1
#elif defined(__linux__)
#  include <sys/epoll.h>
#  include <sys/eventfd.h>
#  define EVLOOP_USE_EPOLL  1
#else
#  error "Event loop requires kqueue (macOS/BSD) or epoll (Linux)"
#endif

/* ── Constants ────────────────────────────────────────────────────────── */

/* Max events returned per kevent()/epoll_wait() call. */
#define EVLOOP_MAX_EVENTS 256

/* ── Per-connection deadlines ─────────────────────────────────────────── */
/*
 * Every connection is in one timed phase, each with its own limit from
 * g_march_https (design: specs/2026-11-05-https-server-design.md, "Timeouts"):
 *
 *   PH_HANDSHAKE  TLS handshake not finished              handshake_secs
 *   PH_IDLE       keep-alive, no request bytes            idle_secs
 *   PH_HEADERS    request started, headers incomplete     header_secs, from the FIRST byte
 *   PH_BODY       headers in, body incomplete             progress_secs, reset by each read
 *   PH_WRITE      response waiting on a full socket       progress_secs, reset by each send
 *   PH_H2         HTTP/2, not writing: the engine's timers (preface,
 *                 header block, each request body, stalled output, idle);
 *                 expiry asks the engine (march_h2_conn_tick), not a close
 *   PH_NONE       upgraded WebSocket: not timed here
 *
 * The deadlines live in a per-thread hashed timing wheel: TW_SLOTS lists of
 * connections, one per TW_TICK_MS tick, a connection in the slot of its
 * deadline's tick (deadlines more than a turn away share slots with nearer
 * ones and are skipped until their turn).  Entering a phase, resetting a
 * progress deadline and closing are all O(1): no reordering per request,
 * whatever the number of connections.  A deadline fires at most one tick
 * late, never early.  After every kevent/epoll_wait the ticks that have
 * passed are swept; the wait itself is bounded by the end of the next
 * non-empty slot's tick.
 */
enum { PH_NONE = 0, PH_HANDSHAKE, PH_IDLE, PH_HEADERS, PH_BODY, PH_WRITE,
       PH_H2 };   /* HTTP/2: the engine's own deadline (march_h2_conn_deadline) */

#define TW_TICK_MS 32
#define TW_SLOTS   1024                      /* power of two: ~33 s a turn */
#define TW_WORDS   (TW_SLOTS / 64)

/* Allocated by the thread's first timed connection (8 KB of slots): a
 * thread that never times one pays nothing. */
static _Thread_local conn_state_t **tl_tw;
static _Thread_local uint64_t      tl_tw_bits[TW_WORDS];  /* non-empty slots */
static _Thread_local int64_t       tl_tw_cursor = -1;     /* next tick to sweep */
static _Thread_local int           tl_tw_n;               /* timed connections */

static int64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static inline int tw_slot_of(int64_t deadline_ms) {
    return (int)((deadline_ms / TW_TICK_MS) & (TW_SLOTS - 1));
}

static void tw_unlink(conn_state_t *c) {
    if (c->tw_slot == 0) return;
    int s = c->tw_slot - 1;
    if (c->tw_prev) c->tw_prev->tw_next = c->tw_next;
    else            tl_tw[s] = c->tw_next;
    if (c->tw_next) c->tw_next->tw_prev = c->tw_prev;
    if (!tl_tw[s]) tl_tw_bits[s >> 6] &= ~(1ull << (s & 63));
    c->tw_next = c->tw_prev = NULL;
    c->tw_slot = 0;
    tl_tw_n--;
}

static void tw_link(conn_state_t *c) {
    int s = tw_slot_of(c->deadline_ms);
    c->tw_prev = NULL;
    c->tw_next = tl_tw[s];
    if (tl_tw[s]) tl_tw[s]->tw_prev = c;
    tl_tw[s] = c;
    tl_tw_bits[s >> 6] |= 1ull << (s & 63);
    c->tw_slot = s + 1;
    tl_tw_n++;
}

static int phase_secs(int phase) {
    switch (phase) {
    case PH_HANDSHAKE: return g_march_https.handshake_secs;
    case PH_IDLE:      return g_march_https.idle_secs;
    case PH_HEADERS:   return g_march_https.header_secs;
    case PH_BODY:
    case PH_WRITE:     return g_march_https.progress_secs;
    default:           return 0;
    }
}

/* Time [phase] out at [deadline] (now_ms clock; a time already past fires
 * at the next sweep). */
static void conn_set_deadline(conn_state_t *c, int phase, int64_t deadline) {
    c->timed_phase = phase;
    if (!tl_tw) {
        tl_tw = calloc(TW_SLOTS, sizeof *tl_tw);
        if (!tl_tw) return;                  /* untimed rather than crash */
    }
    int64_t now = now_ms();
    if (tl_tw_cursor < 0) tl_tw_cursor = now / TW_TICK_MS;
    if (deadline < now) deadline = now;      /* never a slot already swept */
    c->deadline_ms = deadline;
    /* Same slot (a reset within the tick): only the deadline moves. */
    if (c->tw_slot && c->tw_slot - 1 == tw_slot_of(c->deadline_ms)) return;
    tw_unlink(c);
    tw_link(c);
}

/* Enter [phase] with a fresh deadline (also used to reset a progress
 * deadline). PH_NONE takes the connection off the wheel. */
static void conn_set_phase(conn_state_t *c, int phase) {
    c->timed_phase = phase;
    int secs = phase_secs(phase);
    if (phase == PH_NONE || secs <= 0) { tw_unlink(c); return; }
    conn_set_deadline(c, phase, now_ms() + (int64_t)secs * 1000);
}

/* Milliseconds until the next non-empty slot's tick ends, capped at
 * [cap_ms]: by then any deadline in it that is due this turn has passed. */
static int tw_wait_ms(int cap_ms) {
    if (tl_tw_n == 0) return cap_ms;
    /* The cursor is the last tick swept (its slot may still hold entries
     * due later in that tick): scan from it. */
    int64_t now = now_ms();
    int start = (int)(tl_tw_cursor & (TW_SLOTS - 1));
    int max_ticks = cap_ms / TW_TICK_MS + 1;
    for (int d = 0; d < max_ticks && d < TW_SLOTS; d++) {
        int s = (start + d) & (TW_SLOTS - 1);
        if ((s & 63) == 0 && d + 64 <= max_ticks && tl_tw_bits[s >> 6] == 0) {
            d += 63;                                  /* a whole empty word */
            continue;
        }
        if (tl_tw_bits[s >> 6] & (1ull << (s & 63))) {
            int64_t w = (tl_tw_cursor + d + 1) * TW_TICK_MS - now;
            if (w < 0) w = 0;
            return w < cap_ms ? (int)w : cap_ms;
        }
    }
    return cap_ms;
}

/* ── Shutdown flag (shared with march_http.c) ─────────────────────────── */

extern _Atomic int g_http_shutdown;

/* ── Per-thread event loop arguments ──────────────────────────────────── */

/* One listening socket of this thread: the main port ([0]) or an extra
 * listener (HttpServer.listener / plain_listener, g_march_https.listeners). */
typedef struct {
    int      fd;          /* SO_REUSEPORT fd owned by this thread; -1 until bound
                             (bootstrap mode: a TLS listener waits for a certificate) */
    int      port;
    int      tls;         /* serves HTTPS */
    uint32_t protos;      /* its ALPN list (march_tls_session.h); 0 = [http/1.1] */
    void    *pipeline;    /* March closure (Conn → Conn) */
    int      h3;          /* HTTP/3 has the port too: the server's own, over TLS */
} evloop_listener_t;

#define EVLOOP_MAX_LISTENERS (1 + MARCH_HTTP_MAX_LISTENERS)

typedef struct {
    int               n;
    evloop_listener_t l[EVLOOP_MAX_LISTENERS];
    march_h3_host_t  *h3;     /* NULL, or this thread serves HTTP/3 and nothing else */
} evloop_thread_arg_t;

/* epoll user data for listener i (a conn_state_t pointer otherwise; 3 is
 * EVLOOP_WAKE).  No allocation lives at these addresses. */
#define EVLOOP_LISTENER_TAG_BASE 16u
#define EVLOOP_LISTENER_TAG(i) ((void *)(uintptr_t)(EVLOOP_LISTENER_TAG_BASE + (unsigned)(i)))

/* ── Alt-Svc ──────────────────────────────────────────────────────────── */

/* How a browser finds HTTP/3 (RFC 7838): the server's answers over HTTP/1.1 and
 * HTTP/2 name it, and the browser remembers it for a day.  NULL until the UDP
 * socket is open. */
static const char *_Atomic g_alt_svc;

static const char *alt_svc_for(int h3) {
    return h3 ? atomic_load_explicit(&g_alt_svc, memory_order_acquire) : NULL;
}

/* ── Create a SO_REUSEPORT listener ───────────────────────────────────── */

static int create_reuseport_listener(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int opt = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
#if defined(SO_REUSEPORT)
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &opt, sizeof(opt));
#endif

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family      = AF_INET;
    addr.sin_addr.s_addr = march_http_bind_addr;
    addr.sin_port        = htons((uint16_t)port);

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, MARCH_HTTP_LISTEN_BACKLOG) < 0) {
        close(fd);
        return -1;
    }
    if (march_set_nonblocking(fd) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

/* ── Accept a new connection ──────────────────────────────────────────── */

/* Does a listener's protocol list (MTS_PROTOS packing; 0 is [HTTP1]) hold [id]? */
static int protos_has(uint32_t protos, uint32_t id) {
    if (protos == 0) return id == MTS_PROTO_HTTP1;
    for (; protos; protos >>= 4)
        if ((protos & 0xfu) == id) return 1;
    return 0;
}

static void accept_connections(const evloop_listener_t *l, int evfd) {
    /* Accept in a loop — edge-triggered kqueue/epoll may batch multiple
     * ready connections into a single event. */
    for (;;) {
        struct sockaddr_in6 client_addr = {0};   /* room for either family */
        socklen_t client_len = sizeof(client_addr);
        int cfd = accept(l->fd,
                          (struct sockaddr *)&client_addr, &client_len);
        if (cfd < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK)
                break;   /* no more pending connections */
            if (errno == EINTR)
                continue;
            break;   /* unexpected error */
        }
        march_handle_fd_accepted(cfd);   /* a stale cancel on the number goes */

        /* Set non-blocking and TCP_NODELAY. */
        march_set_nonblocking(cfd);
#if defined(IPPROTO_TCP) && defined(TCP_NODELAY)
        {
            int one = 1;
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        }
#endif

        /* Allocate per-connection state. */
        conn_state_t *c = conn_state_alloc();
        if (!c) { close(cfd); continue; }
        c->fd       = cfd;
        c->peer     = client_addr;
        c->phase    = CONN_PHASE_READING;
        c->pipeline = l->pipeline;
        c->protos   = l->protos;
        c->h3       = l->h3;
        /* A listener that offers HTTP/2 decides per connection: by ALPN
         * after the handshake, or (cleartext) by the client's first bytes. */
        c->h2_mode  = protos_has(l->protos, MTS_PROTO_H2) ? 1 : 0;
        if (l->tls) {
            /* The session takes its own reference to the current context;
             * a later certificate swap leaves this connection's alone. */
            march_tls_session_t *s = mts_new_from_slot();
            if (!s) { close(cfd); conn_state_free(c); continue; }
            /* ALPN follows the listener the client connected to. */
            if (l->protos) mts_set_protocols(s, l->protos);
            c->tls = s;
            mts_registry_put(cfd, s);
            conn_set_phase(c, PH_HANDSHAKE);
        } else {
            conn_set_phase(c, PH_IDLE);
        }

        /* Register for readability. */
#if EVLOOP_USE_KQUEUE
        struct kevent ev;
        EV_SET(&ev, cfd, EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, c);
        kevent(evfd, &ev, 1, NULL, 0, NULL);
#elif EVLOOP_USE_EPOLL
        struct epoll_event ev;
        ev.events  = EPOLLIN | EPOLLET;
        ev.data.ptr = c;
        epoll_ctl(evfd, EPOLL_CTL_ADD, cfd, &ev);
#endif
    }
}

/* ── Arm fd for writing (switch from read → write interest) ───────────── */

static void arm_write(int evfd, conn_state_t *c) {
#if EVLOOP_USE_KQUEUE
    struct kevent evs[2];
    /* Remove read filter, add write filter.  EV_CLEAR = edge-triggered. */
    EV_SET(&evs[0], c->fd, EVFILT_READ,  EV_DELETE, 0, 0, NULL);
    EV_SET(&evs[1], c->fd, EVFILT_WRITE, EV_ADD | EV_CLEAR, 0, 0, c);
    kevent(evfd, evs, 2, NULL, 0, NULL);
#elif EVLOOP_USE_EPOLL
    struct epoll_event ev;
    ev.events   = EPOLLOUT | EPOLLET;
    ev.data.ptr = c;
    epoll_ctl(evfd, EPOLL_CTL_MOD, c->fd, &ev);
#endif
}

/* ── Arm fd for reading ───────────────────────────────────────────────── */

static void arm_read(int evfd, conn_state_t *c) {
#if EVLOOP_USE_KQUEUE
    struct kevent evs[2];
    EV_SET(&evs[0], c->fd, EVFILT_WRITE, EV_DELETE, 0, 0, NULL);
    EV_SET(&evs[1], c->fd, EVFILT_READ,  EV_ADD | EV_CLEAR, 0, 0, c);
    kevent(evfd, evs, 2, NULL, 0, NULL);
#elif EVLOOP_USE_EPOLL
    struct epoll_event ev;
    ev.events   = EPOLLIN | EPOLLET;
    ev.data.ptr = c;
    epoll_ctl(evfd, EPOLL_CTL_MOD, c->fd, &ev);
#endif
}

/* Ask for a readable event again while the fd is already armed for read:
 * re-adding the filter (kqueue) or re-modifying it (epoll) re-checks
 * readiness, so bytes already sitting in the socket raise an event. */
static void rearm_read(int evfd, conn_state_t *c) {
#if EVLOOP_USE_KQUEUE
    struct kevent ev;
    EV_SET(&ev, c->fd, EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, c);
    kevent(evfd, &ev, 1, NULL, 0, NULL);
#elif EVLOOP_USE_EPOLL
    struct epoll_event ev;
    ev.events   = EPOLLIN | EPOLLET;
    ev.data.ptr = c;
    epoll_ctl(evfd, EPOLL_CTL_MOD, c->fd, &ev);
#endif
}

/* ── Close and free a connection ──────────────────────────────────────── */

/* This thread's HTTP/2 connections, and whether its loop is stopping
 * (h2_stop_all). */
static _Thread_local conn_state_t *tl_h2_conns;
static _Thread_local int           tl_h2_stopping;

static void h2_conn_link(conn_state_t *c) {
    c->h2_prev = NULL;
    c->h2_next = tl_h2_conns;
    if (tl_h2_conns) tl_h2_conns->h2_prev = c;
    tl_h2_conns = c;
}

static void h2_conn_unlink(conn_state_t *c) {
    if (c->h2_prev) c->h2_prev->h2_next = c->h2_next;
    else            tl_h2_conns = c->h2_next;
    if (c->h2_next) c->h2_next->h2_prev = c->h2_prev;
    c->h2_next = c->h2_prev = NULL;
}

/* Release the handler results parked behind a deferred write (their slots
 * go with the write block). */
static void release_pending(conn_state_t *c) {
    if (c->pending_release_n > 0)
        march_http_release_conns(c->pending_release, &c->pending_release_n);
}

/* The Socket in this connection's Conns, made at its first request. By then
 * it is known whether the connection speaks HTTP/2, and that never changes. */
static void conn_make_sock(conn_state_t *c) {
    if (!c->sock)
        c->sock = march_http_conn_sock(c->fd, (const struct sockaddr *)&c->peer, c->tls != NULL,
                                       c->h2 ? MARCH_HTTP_V2 : MARCH_HTTP_V1);
}

static void close_conn(int evfd, conn_state_t *c) {
    tw_unlink(c);
    c->timed_phase = PH_NONE;
    if (c->mux.jobs > 0) {
        /* HTTP/2 jobs still hold this connection's Conns: stop its events
         * now, close when the last is back (h2_job_back).  The fd stays
         * open meanwhile, so its number cannot be reused under them. */
        if (!c->close_pending) {
            c->close_pending = 1;
#if EVLOOP_USE_KQUEUE
            struct kevent ev[2];
            EV_SET(&ev[0], c->fd, EVFILT_READ,  EV_DELETE, 0, 0, NULL);
            EV_SET(&ev[1], c->fd, EVFILT_WRITE, EV_DELETE, 0, 0, NULL);
            for (int i = 0; i < 2; i++) kevent(evfd, &ev[i], 1, NULL, 0, NULL);
#elif EVLOOP_USE_EPOLL
            epoll_ctl(evfd, EPOLL_CTL_DEL, c->fd, NULL);
#endif
        }
        return;
    }
    if (c->ws_closure) { march_decrc(c->ws_closure); c->ws_closure = NULL; }
    free(c->ws_key);
    c->ws_key = NULL;
    c->ws_pending = 0;
    if (c->tls) {
        /* One best-effort close_notify, then forget the session BEFORE the
         * fd is closed: a new connection reusing the number must never find
         * this session in the registry. */
        mts_shutdown(c->tls);
        (void)march_tls_flush(c, NULL);
        mts_registry_take(c->fd);
        mts_free(c->tls);
        c->tls = NULL;
        march_tls_conn_free_out(c);
    }
#if EVLOOP_USE_KQUEUE
    /* kqueue automatically removes filters when fd is closed. */
    (void)evfd;
#elif EVLOOP_USE_EPOLL
    epoll_ctl(evfd, EPOLL_CTL_DEL, c->fd, NULL);
#endif
    if (c->h2) h2_conn_unlink(c);
    march_http_conn_sock_done(c->sock);     /* before the number can be reused */
    c->sock = NULL;
    close(c->fd);
    release_pending(c);
    if (c->h2) { march_h2_conn_free(c->h2); c->h2 = NULL; }
    conn_state_free(c);
}

/* Close every connection whose phase deadline has passed: walk the slots
 * of the ticks since the last sweep, up to and including the current one
 * (whose not-yet-due entries stay, so it is walked again next time). */
static void h2_on_timer(int evfd, conn_state_t *c);

static void sweep_deadlines(int evfd) {
    if (tl_tw_cursor < 0) return;
    conn_state_t *due = NULL;     /* HTTP/2 timers: run after the walk */
    int64_t now = now_ms(), now_tick = now / TW_TICK_MS;
    if (tl_tw_n == 0) { tl_tw_cursor = now_tick; return; }
    int64_t from = tl_tw_cursor;
    if (now_tick - from >= TW_SLOTS) from = now_tick - TW_SLOTS + 1;  /* a full turn */
    for (int64_t t = from; t <= now_tick && tl_tw_n > 0; t++) {
        int s = (int)(t & (TW_SLOTS - 1));
        conn_state_t *c = tl_tw[s];
        while (c) {
            conn_state_t *next = c->tw_next;
            if (c->deadline_ms <= now) {
                if (c->timed_phase == PH_H2) {
                    tw_unlink(c);             /* h2_on_timer may relink it */
                    c->tw_next = due;
                    due = c;
                } else {
                    close_conn(evfd, c);
                }
            }
            c = next;
        }
    }
    tl_tw_cursor = now_tick;
    while (due) {
        conn_state_t *c = due;
        due = c->tw_next;
        c->tw_next = NULL;
        h2_on_timer(evfd, c);
    }
}

/* After a read: which phase is the connection in now? Empty buffer: idle
 * (a fresh keep-alive deadline). Headers complete but not the body: body,
 * whose deadline moves with every read that brought bytes. Otherwise the
 * request's headers are still arriving: the header deadline runs from the
 * first byte and is NOT moved by later bytes (a slowloris drip). */
static void update_read_phase(conn_state_t *c, int got_bytes, int dispatched) {
    if (c->tls && !mts_is_established(c->tls)) return;   /* still PH_HANDSHAKE */
    if (c->rbuf_len == 0) {
        if (c->timed_phase != PH_IDLE || got_bytes) conn_set_phase(c, PH_IDLE);
        return;
    }
    /* Still in the body of the request at the front of the buffer (nothing
     * was dispatched since): its headers are known complete, so skip the
     * scan; a large upload would otherwise rescan its whole buffer on
     * every read. */
    int headers_done = (c->timed_phase == PH_BODY && !dispatched) ||
                       march_http_has_header_end(c->rbuf, c->rbuf_len);
    if (headers_done) {
        if (c->timed_phase != PH_BODY || got_bytes) conn_set_phase(c, PH_BODY);
    } else if (c->timed_phase != PH_HEADERS) {
        conn_set_phase(c, PH_HEADERS);
    }
}

/* Hand a batch's results to the connection until its deferred write drains
 * (handle_write) or it closes (close_conn/detach_conn).  At most one batch
 * is ever in flight per connection — reads are not re-armed while writing —
 * so the array never overflows; the fallback release only guards a
 * programming error. */
static void park_pending(conn_state_t *c, void **conns, int *n) {
    for (int i = 0; i < *n; i++) {
        if (conn_state_park_pending(c, conns[i]) != 0)
            march_http_release_conn(conns[i]);
    }
    *n = 0;
}

/* Before parking results behind a deferred write: the write block (which
 * holds the slots) must exist.  Out of memory: release the results, close
 * the connection and return 0 — nothing may point into them afterwards. */
static int defer_reserve(int evfd, conn_state_t *c, void **conns, int *n) {
    if (conn_state_reserve_write(c) == 0) return 1;
    march_http_release_conns(conns, n);
    close_conn(evfd, c);
    return 0;
}

/* ── Detach a connection from the event loop without closing the fd ───── */
/* Used for WebSocket upgrades: the fd is handed off to its handler
 * (march_ws_spawn_handler). */

static void detach_conn(int evfd, conn_state_t *c) {
    tw_unlink(c);                            /* a WebSocket is not timed here */
#if EVLOOP_USE_KQUEUE
    /* Explicitly delete both kqueue filters.  We are NOT closing the fd, so
     * kqueue won't remove them automatically, and a WebSocket handed off
     * from the write phase (a wss:// upgrade waiting for its earlier
     * responses to drain) still has its write filter, whose events would
     * otherwise arrive for a recycled conn_state_t. Deleted one at a time:
     * a missing filter fails its own change only. */
    struct kevent ev;
    EV_SET(&ev, c->fd, EVFILT_READ, EV_DELETE, 0, 0, NULL);
    kevent(evfd, &ev, 1, NULL, 0, NULL);   /* ignore error — filter may be gone */
    EV_SET(&ev, c->fd, EVFILT_WRITE, EV_DELETE, 0, 0, NULL);
    kevent(evfd, &ev, 1, NULL, 0, NULL);
#elif EVLOOP_USE_EPOLL
    epoll_ctl(evfd, EPOLL_CTL_DEL, c->fd, NULL);
#endif
    /* Do NOT close c->fd — the WebSocket handler takes ownership (through a
     * box of its own); this connection's Conns no longer reach it. */
    march_http_conn_sock_handoff(c->sock);
    c->sock = NULL;
    march_tls_conn_free_out(c);
    release_pending(c);
    if (c->h2) { march_h2_conn_free(c->h2); c->h2 = NULL; }
    conn_state_free(c);
}

/* Hand an upgraded connection to its WebSocket handler (a green thread, or
 * an OS thread under MARCH_WS_OS_THREADS=1; march_ws_spawn_handler): the
 * loop forgets it (the TLS session stays registered under the fd, now in
 * WebSocket mode) and the handler sends the 101 and runs the closure. */
static void evloop_ws_handoff(int evfd, conn_state_t *c) {
    int   fd  = c->fd;
    march_tls_session_t *tls = c->tls;
    void *clo = c->ws_closure;
    char *key = c->ws_key;
    size_t klen = c->ws_key_len;
    c->tls = NULL;
    c->ws_closure = NULL;
    c->ws_key = NULL;
    c->ws_pending = 0;
    detach_conn(evfd, c);
    if (tls) mts_ws_begin(tls);
    if (march_ws_spawn_handler(fd, tls, clo, key, klen) == 0) return;
    free(key);
    march_decrc(clo);
    march_ws_tls_teardown(fd, tls);
}

/* ── Defer a partial/EAGAIN write to handle_write ─────────────────────── */

static void evloop_defer_write(int evfd, conn_state_t *c,
                                struct iovec *remaining, int n_remaining,
                                size_t scratch_used, int keep_alive) {
    if (conn_state_reserve_write(c) != 0) { close_conn(evfd, c); return; }
    /* Snapshot TLS scratch so iovecs remain valid after handle_read returns.
     * scratch_snap is MARCH_RESPONSE_SCRATCH_SIZE bytes — always fits. */
    if (scratch_used > 0) {
        assert(scratch_used <= MARCH_RESPONSE_SCRATCH_SIZE);
        march_http_snapshot_scratch(remaining, n_remaining, c->scratch_snap, scratch_used);
        c->scratch_snap_len = scratch_used;
    }

    int copy = n_remaining < CONN_BATCH_IOV_MAX ? n_remaining : CONN_BATCH_IOV_MAX;
    memcpy(c->wbuf, remaining, (size_t)copy * sizeof(struct iovec));
    c->wbuf_count = copy;
    c->wbuf_pos   = 0;
    c->keep_alive = keep_alive;
    c->phase      = CONN_PHASE_WRITING;
    conn_set_phase(c, PH_WRITE);
    arm_write(evfd, c);
}

/* ── Handle a readable connection ─────────────────────────────────────── */

/* Send a TLS connection's pending ciphertext. Returns 1 when all of it is
 * out; 0 when the rest waits for writability (the connection is now in the
 * write phase, armed for write, and keeps [keep_alive] for when it drains);
 * -1 after closing the connection on an error. */
static int tls_send_or_defer(int evfd, conn_state_t *c, int keep_alive) {
    io_result_t f = march_tls_flush(c, NULL);
    if (f == IO_COMPLETE) return 1;
    if (f == IO_ERROR) { close_conn(evfd, c); return -1; }
    c->keep_alive = keep_alive;
    c->phase      = CONN_PHASE_WRITING;
    if (mts_is_established(c->tls)) conn_set_phase(c, PH_WRITE);
    arm_write(evfd, c);
    return 0;
}

/* Write a batch: plaintext connections writev it; TLS ones encrypt it into
 * the session (the bytes are copied, so the batch is "all written" and its
 * results may be released) and send it later with tls_send_or_defer. */
static ssize_t conn_out(conn_state_t *c, struct iovec *iov, int n) {
    if (!c->tls) return writev(c->fd, iov, n);
    if (march_tls_write_iov(c, iov, n) != 0) { errno = EIO; return -1; }
    size_t total = 0;
    for (int i = 0; i < n; i++) total += iov[i].iov_len;
    return (ssize_t)total;
}

/* The request at the front of rbuf is over march_http_max_request(): one
 * best-effort 413 (it is ~100 bytes, so an idle socket takes it at once; the
 * loop never waits on a client for it), then close without reading the
 * rest of the body. */
static void reject_too_large(int evfd, conn_state_t *c) {
    if (c->tls) {
        struct iovec v = { (void *)march_http_413_response, march_http_413_response_len };
        if (march_tls_write_iov(c, &v, 1) == 0) (void)march_tls_flush(c, NULL);
    } else {
        (void)send(c->fd, march_http_413_response, march_http_413_response_len, 0);
        shutdown(c->fd, SHUT_WR);
    }
    close_conn(evfd, c);
}

/* The request at the front of rbuf failed to parse: answer 400 (or 501 for
 * an unsupported Transfer-Encoding), best effort like reject_too_large, and
 * close.  Nothing after it can be trusted to start a request. */
static void reject_bad_request(int evfd, conn_state_t *c, int parse_result) {
    size_t      len  = 0;
    const char *resp = march_http_reject_response(parse_result, &len);
    if (c->tls) {
        struct iovec v = { (void *)resp, len };
        if (march_tls_write_iov(c, &v, 1) == 0) (void)march_tls_flush(c, NULL);
    } else {
        (void)send(c->fd, resp, len, 0);
        shutdown(c->fd, SHUT_WR);
    }
    close_conn(evfd, c);
}

/* Drop the first [k] bytes of c->rbuf (requests already served). */
static void rbuf_consume(conn_state_t *c, size_t k) {
    if (k >= c->rbuf_len) { c->rbuf_len = 0; return; }
    if (k == 0) return;
    memmove(c->rbuf, c->rbuf + k, c->rbuf_len - k);
    c->rbuf_len -= k;
}

/* ── Handlers on green threads hosted by the loop ─────────────────────── */
/*
 * The loop parses a connection's buffered requests and builds their Conns,
 * then runs the batch's handlers as ONE green thread hosted by this loop
 * thread itself (march_sched_host_spawn, march_scheduler.h):
 *
 *   - A batch whose handlers never park runs to completion in place -- one
 *     context switch in and one out, on this thread -- and its responses are
 *     written at once, exactly as when the handlers ran inline.
 *   - A handler that parks (march_sched_wait_fd on a database socket, a
 *     sleep, an actor call) suspends its green thread and the loop carries
 *     on serving every other connection.  By default the green thread then
 *     leaves the loop (march_sched_host_set_release) and finishes on
 *     whichever scheduler thread its wake lands on, so the work after a
 *     database round trip runs on every core.  Once the batch is done its
 *     results go on the loop's done list, the loop is woken (EVFILT_USER /
 *     eventfd), and they are written like any others (evloop_finish_job).
 *     MARCH_HTTP_HANDLER_RESUME=loop keeps it on the loop instead: its wake
 *     puts it on this loop's run queue and the loop resumes it after its
 *     next kevent/epoll_wait.
 *
 * Before this the handlers ran inline on a thread with no green thread to
 * park (march_sched_wait_fd fell back to a blocking poll there), so requests
 * that touched a database ran one at a time per loop thread -- and on macOS,
 * where one loop thread takes every connection (SO_REUSEPORT does not
 * balance), one at a time for the whole server.  Handing each batch to a
 * scheduler thread instead (the first version of this change) fixed that but
 * cost every request a cross-thread hop and a wake, ~6x the latency of a
 * cheap route at one connection.  Hosting keeps the cheap route inline-fast;
 * only a handler that actually waits pays for the hop, once.  Resuming
 * parked handlers on the loop avoids even that, but caps everything they do
 * after their wait at one core per loop thread: on macOS, half the /db
 * throughput of handing them to the schedulers.
 *
 * The loop owns the connection, including its final response writes.
 * A handler that sends an early hint borrows the writer while it runs.
 * While a batch is suspended the connection is `busy`, untimed, and
 * its events are only remembered (read_pending / close_pending) until the
 * results come back; one batch per connection is in flight at a time, so
 * responses still go out in request order.
 *
 * MARCH_HTTP_INLINE_HANDLERS=1 runs the handlers inline on the loop thread,
 * the old way. */

typedef struct evloop_ctx evloop_ctx_t;

typedef struct evloop_job {
    struct evloop_job *next;
    evloop_ctx_t      *ctx;
    conn_state_t      *c;
    void              *pipeline;
    closure_fn_t       fn;
    int                n;        /* requests parsed */
    int                ran;      /* handlers run: results[0..ran) */
    int                sent;     /* final responses flushed ahead of hints */
    int                write_failed;
    size_t             served;   /* rbuf bytes of requests 0..ran-1 */
    _Atomic int        state;    /* JOB_RUNNING -> JOB_DONE, or -> JOB_ASYNC -> JOB_DONE */
    void              *conns[EVLOOP_PIPELINE_BATCH];
    int                keep_alives[EVLOOP_PIPELINE_BATCH];
    int                head_only[EVLOOP_PIPELINE_BATCH];
    int                http11[EVLOOP_PIPELINE_BATCH];
    void              *results[EVLOOP_PIPELINE_BATCH];
    size_t             req_end[EVLOOP_PIPELINE_BATCH];  /* where request i ends in rbuf */
    /* A multiplexed connection's job (HTTP/2, HTTP/3): whose requests, by
     * stream, and [c] is NULL.  NULL for an HTTP/1.1 batch. */
    march_mux_t       *mux;
    uint64_t           sids[EVLOOP_PIPELINE_BATCH];     /* request i's stream */
    /* Who runs request i.  0 nobody yet; 1 the job's green thread
     * (it claims each before running it); 2 the loop took it back from a
     * parked job (mux_take_back).  A compare-and-swap from 0 decides, so a
     * request runs exactly once. */
    _Atomic unsigned char claim[EVLOOP_PIPELINE_BATCH];
} evloop_job_t;

/* A job's handoff between the loop and its green thread.  The loop moves
 * RUNNING -> ASYNC when march_sched_host_spawn returns with the batch not
 * done (it parked, or yielded); the green thread moves to DONE when the
 * handlers are, and queues the job for the loop only if it finds ASYNC.  A
 * released green thread (march_sched_host_set_release) can finish on a
 * scheduler before the loop's CAS, which then finds DONE and writes the
 * responses at once. */
enum { JOB_RUNNING = 0, JOB_ASYNC, JOB_DONE };

/* One per loop thread.  The loop thread owns everything but the done list,
 * which green threads append to from any thread under `mu`; `evfd` /
 * `wake_fd` are written by wakers (the host's notify, a finishing job)
 * until `closed`. */
struct evloop_ctx {
    int               evfd;
#if EVLOOP_USE_EPOLL
    int               wake_fd;   /* eventfd registered in evfd */
#endif
    march_sched_host *host;
    pthread_t         loop_thread;
    pthread_mutex_t   mu;
    evloop_job_t     *done_head, *done_tail;  /* finished async jobs, FIFO (mu) */
    int               signalled; /* a wake for the done list is pending (mu) */
    int               closed;    /* no more wakes (mu) */
    int64_t           outstanding;  /* async jobs not yet back (loop only) */
    int               stopping;  /* shutting down: finish batches, then close */
};

static _Thread_local evloop_ctx_t *tl_evctx;

/* epoll user data / kqueue udata for the host's wake. */
#define EVLOOP_WAKE ((void *)3)
/* HTTP/3's socket: nothing to do for the event itself, h3_wait_ms does it. */
#define EVLOOP_H3   ((void *)4)

/* Where a handler that parks finishes.  Default: it leaves the loop at its
 * first park and finishes on the schedulers (march_sched_host_set_release),
 * so the CPU work after a database round trip is spread over every core
 * rather than over the loop thread -- which on macOS, where one loop thread
 * takes every connection, is one core for the whole server.
 * MARCH_HTTP_HANDLER_RESUME=loop resumes it on the loop instead: no
 * cross-thread hop at all, at the cost of that cap. */
static int evloop_release_handlers(void) {
    static int cached = -1;
    if (cached >= 0) return cached;
    const char *v = getenv("MARCH_HTTP_HANDLER_RESUME");
    cached = (v && strcmp(v, "loop") == 0) ? 0 : 1;
    return cached;
}

static int evloop_inline_handlers(void) {
    static int cached = -1;
    if (cached >= 0) return cached;
    const char *v = getenv("MARCH_HTTP_INLINE_HANDLERS");
    cached = (v && v[0] && strcmp(v, "0") != 0 && strcmp(v, "false") != 0
              && strcmp(v, "no") != 0) ? 1 : 0;
    return cached;
}

/* The host's notify: a proc of this loop became runnable on another thread
 * (its socket fired, a timer, an actor's reply).  Called under the host's
 * lock; must not touch the scheduler. */
static void evloop_wake_notify(void *arg) {
    evloop_ctx_t *x = (evloop_ctx_t *)arg;
#if EVLOOP_USE_KQUEUE
    struct kevent ev;
    EV_SET(&ev, 0, EVFILT_USER, 0, NOTE_TRIGGER, 0, EVLOOP_WAKE);
    (void)kevent(x->evfd, &ev, 1, NULL, 0, NULL);
#elif EVLOOP_USE_EPOLL
    uint64_t one = 1;
    (void)!write(x->wake_fd, &one, sizeof one);
#endif
}

static evloop_ctx_t *evloop_ctx_new(int evfd) {
    evloop_ctx_t *x = calloc(1, sizeof *x);
    if (!x) return NULL;
    x->evfd = evfd;
#if EVLOOP_USE_KQUEUE
    struct kevent ev;
    EV_SET(&ev, 0, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, EVLOOP_WAKE);
    if (kevent(evfd, &ev, 1, NULL, 0, NULL) < 0) { free(x); return NULL; }
#elif EVLOOP_USE_EPOLL
    x->wake_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    if (x->wake_fd < 0) { free(x); return NULL; }
    struct epoll_event ev;
    ev.events   = EPOLLIN | EPOLLET;
    ev.data.ptr = EVLOOP_WAKE;
    if (epoll_ctl(evfd, EPOLL_CTL_ADD, x->wake_fd, &ev) < 0) {
        close(x->wake_fd);
        free(x);
        return NULL;
    }
#endif
    x->host = march_sched_host_new(evloop_wake_notify, x);
    if (!x->host) {
#if EVLOOP_USE_EPOLL
        close(x->wake_fd);
#endif
        free(x);
        return NULL;
    }
    march_sched_host_set_release(x->host, evloop_release_handlers());
    x->loop_thread = pthread_self();
    pthread_mutex_init(&x->mu, NULL);
    return x;
}

/* The loop has exited and every hosted batch has finished: no more wakes.
 * The host stays allocated (see march_sched_host_new); the ctx is freed. */
static void evloop_ctx_close(evloop_ctx_t *x) {
    if (!x) return;
    march_sched_host_close(x->host);
    pthread_mutex_lock(&x->mu);
    x->closed = 1;
    pthread_mutex_unlock(&x->mu);
#if EVLOOP_USE_EPOLL
    close(x->wake_fd);
#endif
    free(x);
}

/* Is this handler result a WebSocket upgrade? (Conn.upgrade at +112.) */
static int result_is_upgrade(void *result_conn) {
    void *upgrade_val = *(void **)((char *)result_conn + 112);
    return *(int32_t *)((char *)upgrade_val + 8) == 1;
}

/* The most iovecs march_populate_response_ka can give this result: status
 * line, 4 per header, Date, Alt-Svc (4), Connection (4), then Content-Length, the blank
 * line and the body.  Keep in step with march_populate_response_ka. */
static int result_iov_bound(void *r) {
    int   n   = 1 + 1 + 4 + 4 + 3;
    void *cur = *(void **)((char *)r + 80);         /* resp_headers */
    while (cur && *(int32_t *)((char *)cur + 8) != 0 && n < MARCH_RESPONSE_MAX_IOVEC) {
        n  += 4;
        cur = *(void **)((char *)cur + 24);
    }
    return n < MARCH_RESPONSE_MAX_IOVEC ? n : MARCH_RESPONSE_MAX_IOVEC;
}

/* The connection is exclusively assigned to this job until it returns.
 * Drain preceding responses before writing a hint for the current one. */
static int evloop_flush_for_hints(void *arg) {
    evloop_job_t *j = arg;
    for (; j->sent < j->ran; j->sent++) {
        char *conn = j->results[j->sent];
        int64_t status = *(int64_t *)(conn + 72);
        march_response_t resp;
        march_response_init(&resp);
        march_populate_response_ka(&resp, status ? status : 200,
            *(void **)(conn + 80), *(void **)(conn + 88), j->keep_alives[j->sent],
            j->head_only[j->sent], alt_svc_for(j->c->h3));
        char scratch[MARCH_RESPONSE_SCRATCH_SIZE];
        march_http_snapshot_scratch(resp.iov, resp.iov_count, scratch, resp.scratch_used);
        if (march_http_write_iov(j->c->fd, j->c->tls, resp.iov, resp.iov_count) < 0)
            return -1;
        march_http_release_conn(conn);
    }
    return 0;
}

/* Run a batch's handlers, in order, stopping after a failed handler, a
 * WebSocket upgrade or a request that closes the connection (the requests
 * behind it get no response, as before).
 *
 * Also stopping BEFORE a handler whose response might not fit in the
 * batch's iovec array (CONN_BATCH_IOV_MAX): respond_batch writes the batch
 * whole, and the requests not run stay in rbuf (only [served] bytes are
 * consumed) to be served once that write is out -- by the loop, or after a
 * deferred write drains, by handle_write.  A handler is never run unless
 * its response is sure of a place, so no response is dropped. */
static void evloop_run_handlers(evloop_job_t *j) {
    int iov = 0;                           /* bound on the batch's iovecs so far */
    for (int i = 0; i < j->n; i++) {
        if (iov + MARCH_RESPONSE_MAX_IOVEC > CONN_BATCH_IOV_MAX) break;
        /* One fresh closure reference per call — the compiled apply-fn
         * consumes it (see march_process_one_request in march_http.c). */
        march_incrc_local(j->pipeline);
        march_http_hints_t hints = {
            .sock = j->c->sock, .fd = j->c->fd, .tls = j->c->tls,
            .flush = evloop_flush_for_hints, .flush_arg = j
        };
        void *r = march_http_call_request(j->fn, j->pipeline, j->conns[i],
                                          j->http11[i] ? &hints : NULL);
        j->conns[i] = NULL;                       /* consumed */
        j->results[i] = r;
        j->ran = i + 1;
        j->served = j->req_end[i];
        if (hints.failed) { j->write_failed = 1; break; }
        if (j->sent == i) iov = 0;
        if (!r || result_is_upgrade(r) || !j->keep_alives[i]) break;
        iov += result_iov_bound(r);
    }
}

/* The batch is back on the loop: drop the Conns of requests it did not run
 * (they stay in rbuf and are parsed again), and the served requests from
 * rbuf, before anything is written -- the write paths may return early, and
 * bytes left behind would be parsed, and their handlers run, again. */
static void evloop_settle_job(evloop_job_t *j) {
    for (int i = j->ran; i < j->n; i++)
        if (j->conns[i]) { march_http_release_conn(j->conns[i]); j->conns[i] = NULL; }
    rbuf_consume(j->c, j->served);
}

/* Hosted green-thread entry: run the handlers.  If the loop is already
 * waiting on the batch (JOB_ASYNC: it parked, and the loop returned from
 * march_sched_host_spawn), queue it on the loop's done list and wake the
 * loop unless this IS the loop's thread (a proc resumed by
 * march_sched_host_run, whose caller drains the list next).  Released, this
 * may run on any scheduler thread. */
static void mux_run_handlers(evloop_job_t *j);

static void evloop_job_main(void *arg) {
    evloop_job_t *j = (evloop_job_t *)arg;
    if (j->mux) mux_run_handlers(j);
    else        evloop_run_handlers(j);
    if (atomic_exchange_explicit(&j->state, JOB_DONE, memory_order_acq_rel) != JOB_ASYNC)
        return;                          /* the loop writes it in place */
    evloop_ctx_t *x = j->ctx;
    int on_loop = pthread_equal(pthread_self(), x->loop_thread);
    pthread_mutex_lock(&x->mu);
    j->next = NULL;
    if (x->done_tail) x->done_tail->next = j;
    else              x->done_head = j;
    x->done_tail = j;
    if (!on_loop && !x->signalled && !x->closed) {
        x->signalled = 1;
        evloop_wake_notify(x);
    }
    pthread_mutex_unlock(&x->mu);
}

/* Outcome of writing a batch's responses. */
enum { RB_CONTINUE = 0,   /* sent; the connection is open and reading */
       RB_STOP };         /* closed, write deferred, or handed to a WebSocket */

/* Write the responses for results[0..ran) — in order; a NULL result is a
 * handler that failed (500, then close). */
static int respond_batch(int evfd, conn_state_t *c, void **results,
                         const int *keep_alives, const int *head_only, int ran) {
    /* Build all N responses into a single iovec batch. */
    struct iovec     batch_iov[CONN_BATCH_IOV_MAX];
    int              batch_n = 0;
    march_response_t bresp;
    bresp.iov_count    = 0;
    bresp.scratch_used = 0;

    int batch_keep_alive = 1;
    /* Results whose iovecs are in batch_iov.  Released after the writev
     * that drains them, or parked on the connection (pending_release)
     * when the write is deferred — their body/header strings are what
     * the deferred iovecs point at. */
    void *done_conns[EVLOOP_PIPELINE_BATCH];
    int   done_n = 0;

    for (int i = 0; i < ran; i++) {
        int   keep_alive  = keep_alives[i];
        void *result_conn = results[i];

        if (!result_conn) {
            if (batch_n > 0) { conn_out(c, batch_iov, batch_n); }
            if (c->tls) (void)march_tls_flush(c, NULL);
            else march_http_send_handler_error(c->fd, head_only[i]);
            march_http_release_conns(done_conns, &done_n);
            close_conn(evfd, c);
            return RB_STOP;
        }

        /* WebSocket upgrade: hand the fd off to the handler that sends
         * the 101 and runs the March WS closure (evloop_ws_handoff).
         * The event-loop thread retains no reference to the fd after
         * this point. */
        char *rc_p = (char *)result_conn;
        if (result_is_upgrade(result_conn)) {
            /* WebSocket upgrade. The handler runs on its own green
             * thread with the fd; this loop thread never waits on the
             * client: the 101 is sent from the handler, and over TLS the
             * batch's earlier responses drain first through the normal
             * write phase (ws_pending, finished in handle_write). */
            void *upgrade_val = *(void **)(rc_p + 112);
            void *ws_closure = *(void **)((char *)upgrade_val + 16);
            march_string *ws_key = (march_string *)find_ws_key_header(*(void **)(rc_p + 56));
            if (!ws_key || ws_key->len <= 0 || ws_key->len > 256) {
                /* Not a WebSocket handshake (a plain GET to the socket's
                 * route): no 101 is possible, so 400, like any request the
                 * server cannot serve, and close (RFC 6455 4.2.1). */
                march_http_release_conns(done_conns, &done_n);
                march_http_release_conn(result_conn);
                reject_bad_request(evfd, c, MARCH_HTTP_PARSE_BAD);
                return RB_STOP;
            }
            c->ws_key = malloc((size_t)ws_key->len);
            if (!c->ws_key) {
                march_http_release_conns(done_conns, &done_n);
                march_http_release_conn(result_conn);
                close_conn(evfd, c);
                return RB_STOP;
            }
            memcpy(c->ws_key, ws_key->data, (size_t)ws_key->len);
            c->ws_key_len = (size_t)ws_key->len;
            /* The WS handler's call consumes one closure reference; the
             * result's `upgrade` field owns another, released with the
             * result just below. */
            march_incrc(ws_closure);
            c->ws_closure = ws_closure;

            if (batch_n > 0) {
                if (c->tls) conn_out(c, batch_iov, batch_n);
                else writev(c->fd, batch_iov, batch_n);
            }
            march_http_release_conns(done_conns, &done_n);
            march_http_release_conn(result_conn);
            if (c->tls) {
                int sent = tls_send_or_defer(evfd, c, 1);
                if (sent < 0) return RB_STOP;                 /* closed */
                if (sent == 0) { c->ws_pending = 1; return RB_STOP; }
            }
            evloop_ws_handoff(evfd, c);
            return RB_STOP;
        }

        int64_t resp_status  = *(int64_t *)(rc_p + 72);
        void   *resp_headers = *(void **)(rc_p + 80);
        void   *resp_body    = *(void **)(rc_p + 88);
        if (resp_status == 0) resp_status = 200;

        march_response_clear_no_free(&bresp);
        march_populate_response_ka(&bresp, resp_status,
                                    resp_headers, resp_body, keep_alive, head_only[i], alt_svc_for(c->h3));
        /* Cannot happen: evloop_run_handlers ran no handler whose response
         * might not fit (result_iov_bound).  Should it ever, close rather
         * than overrun batch_iov or drop a response quietly.  (Until 2026-12
         * a full batch was written early here and the result ignored, so a
         * slow reader lost the responses that writev could not take.) */
        if (batch_n + bresp.iov_count > CONN_BATCH_IOV_MAX) {
            march_http_release_conns(done_conns, &done_n);
            for (int k = i; k < ran; k++) march_http_release_conn(results[k]);
            close_conn(evfd, c);
            return RB_STOP;
        }
        memcpy(batch_iov + batch_n, bresp.iov,
               (size_t)bresp.iov_count * sizeof(struct iovec));
        batch_n += bresp.iov_count;
        done_conns[done_n++] = result_conn;

        batch_keep_alive = keep_alive;
        if (!keep_alive) break;
    }

    if (batch_n == 0) return RB_CONTINUE;

    if (c->tls) {
        ssize_t w = conn_out(c, batch_iov, batch_n);
        /* Encrypted (copied) into the session: the results are done. */
        march_http_release_conns(done_conns, &done_n);
        if (w < 0) { close_conn(evfd, c); return RB_STOP; }
        int s = tls_send_or_defer(evfd, c, batch_keep_alive);
        if (s <= 0) return RB_STOP;
        if (!batch_keep_alive) { close_conn(evfd, c); return RB_STOP; }
        return RB_CONTINUE;
    }

    /* ── Single non-blocking writev for the entire batch ─────── */
    ssize_t nsent = writev(c->fd, batch_iov, batch_n);

    if (nsent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
        if (!defer_reserve(evfd, c, done_conns, &done_n)) return RB_STOP;
        park_pending(c, done_conns, &done_n);
        evloop_defer_write(evfd, c, batch_iov, batch_n,
                           bresp.scratch_used, batch_keep_alive);
        return RB_STOP;
    }

    if (nsent < 0) {
        march_http_release_conns(done_conns, &done_n);
        close_conn(evfd, c);
        return RB_STOP;
    }

    /* Partial send — advance past sent iovecs, defer rest. */
    {
        size_t total = 0;
        for (int j = 0; j < batch_n; j++) total += batch_iov[j].iov_len;
        if ((size_t)nsent < total) {
            int    rem_pos = 0;
            size_t rem     = (size_t)nsent;
            while (rem > 0 && rem_pos < batch_n) {
                if (rem >= batch_iov[rem_pos].iov_len) {
                    rem -= batch_iov[rem_pos].iov_len;
                    rem_pos++;
                } else {
                    batch_iov[rem_pos].iov_base =
                        (char *)batch_iov[rem_pos].iov_base + rem;
                    batch_iov[rem_pos].iov_len -= rem;
                    rem = 0;
                }
            }
            if (!defer_reserve(evfd, c, done_conns, &done_n)) return RB_STOP;
            park_pending(c, done_conns, &done_n);
            evloop_defer_write(evfd, c,
                               batch_iov + rem_pos, batch_n - rem_pos,
                               bresp.scratch_used, batch_keep_alive);
            return RB_STOP;
        }
    }
    /* Every byte of the batch is out: the results' strings are no longer
     * referenced by any iovec. */
    march_http_release_conns(done_conns, &done_n);

    /* Full batch sent in one call (common case). */
    if (!batch_keep_alive) {
        close_conn(evfd, c);
        return RB_STOP;
    }
    return RB_CONTINUE;
}

static int respond_job(int evfd, evloop_job_t *j) {
    if (j->c->close_pending || j->write_failed) {
        for (int i = j->sent; i < j->ran; i++)
            if (j->results[i]) march_http_release_conn(j->results[i]);
        close_conn(evfd, j->c);
        return RB_STOP;
    }
    return respond_batch(evfd, j->c, j->results + j->sent,
                         j->keep_alives + j->sent, j->head_only + j->sent,
                         j->ran - j->sent);
}

/* Serve the complete requests in c->rbuf, batch by batch: each batch's
 * handlers run as a green thread hosted by this loop (or inline, see
 * evloop_inline_handlers).  A batch that parks leaves the connection busy
 * and this returns; evloop_finish_job picks up from there. */
static void serve_buffered(int evfd, conn_state_t *c, int got_bytes) {
    void        *pipeline = c->pipeline;
    char        *clo = (char *)pipeline;
    closure_fn_t fn  = *(closure_fn_t *)(clo + 16);

    while (c->rbuf_len > 0) {
        march_http_request_t reqs[EVLOOP_PIPELINE_BATCH];
        size_t consumed = 0;
        int n = march_http_parse_pipelined(c->rbuf, c->rbuf_len,
                                            reqs, EVLOOP_PIPELINE_BATCH,
                                            &consumed);
        if (n < 0) { reject_bad_request(evfd, c, n); return; }
        if (n == 0) break;

        evloop_job_t  local;
        evloop_job_t *j = &local;
        int green = tl_evctx && !evloop_inline_handlers();
        if (green) {
            j = malloc(sizeof *j);
            if (!j) { j = &local; green = 0; }
        }
        j->next = NULL; j->ctx = tl_evctx; j->c = c;
        j->pipeline = pipeline; j->fn = fn; j->n = n; j->ran = 0;
        j->sent = 0; j->write_failed = 0;
        j->served = 0; j->mux = NULL;
        atomic_init(&j->state, JOB_RUNNING);

        /* Build the Conns here, on the loop, from reqs[i] (pointers into
         * rbuf); each copies every string it keeps (march_string_lit).
         * Where each request ends in rbuf: the next one starts at its method
         * (a CRLF the parser skipped before it goes with the earlier
         * request, harmlessly), the last ends at [consumed].  rbuf is not
         * shifted until the batch is back (evloop_settle_job), and only by
         * the requests it ran; while the batch runs the connection is busy
         * and nothing touches rbuf. */
        conn_make_sock(c);
        for (int i = 0; i < n; i++) {
            j->req_end[i]     = i + 1 < n ? (size_t)(reqs[i + 1].method - c->rbuf) : consumed;
            j->keep_alives[i] = march_detect_keep_alive_simd(&reqs[i]);
            j->head_only[i]   = march_http_request_is_head(&reqs[i]);
            j->http11[i]      = reqs[i].minor_version;
            j->conns[i]       = march_conn_from_parsed(&reqs[i],
                                                        c->rbuf, c->rbuf_len,
                                                        c->sock);
        }

        if (green) {
            if (march_sched_host_spawn(tl_evctx->host, evloop_job_main, j) == 0) {
                int running = JOB_RUNNING;
                if (atomic_compare_exchange_strong_explicit(
                        &j->state, &running, JOB_ASYNC,
                        memory_order_acq_rel, memory_order_acquire)) {
                    /* Parked: the connection waits for evloop_finish_job,
                     * untimed (the client is waiting on us, not we on it). */
                    tl_evctx->outstanding++;
                    c->busy = 1;
                    conn_set_phase(c, PH_NONE);
                    return;
                }
                /* JOB_DONE: finished in place (or, released, already). */
            } else {
                evloop_run_handlers(j);     /* no green thread: inline */
            }
            local = *j;
            free(j);
            j = &local;
        } else {
            evloop_run_handlers(j);
        }
        evloop_settle_job(j);

        if (respond_job(evfd, j) != RB_CONTINUE)
            return;
    }
    /* A pipelined request left behind the ones just served may already show
     * (its headers) that it cannot fit; refuse it now rather than waiting
     * for body bytes the client may hold back (Expect: 100-continue). */
    if (c->rbuf_len > 0 &&
        march_http_request_over_cap(c->rbuf, c->rbuf_len, march_http_max_request())) {
        reject_too_large(evfd, c);
        return;
    }
    conn_state_read_drained(c);   /* an idle connection holds no read buffer */
    update_read_phase(c, got_bytes, 1);
    /* fd stays armed for read (edge-triggered, already registered).  A read
     * that stopped at a full buffer left bytes no new edge will announce.
     * (A batch that parked returned above; evloop_finish_job comes back
     * here once it is written, so the re-arm still happens.) */
    if (c->read_more) rearm_read(evfd, c);
}

static void h2_handle_read(int evfd, conn_state_t *c);
static const march_mux_ops_t h2_mux_ops;

static void handle_read(int evfd, conn_state_t *c) {
    /* Its handlers are running: read once the results are back. */
    if (c->busy) { c->read_pending = 1; return; }
    if (c->h2_mode) { h2_handle_read(evfd, c); return; }

    size_t      before = c->rbuf_len;
    io_result_t r = march_recv_nonblocking(c);
    int         got_bytes = c->rbuf_len > before;

    if (r == IO_ERROR) {
        close_conn(evfd, c);
        return;
    }
    if (r == IO_TOO_LARGE) {
        if (c->tls) (void)march_tls_flush(c, NULL);   /* handshake output first */
        reject_too_large(evfd, c);
        return;
    }

    /* TLS: send what the session produced (handshake messages, tickets). */
    if (c->tls) {
        int s = tls_send_or_defer(evfd, c, 1);
        if (s < 0) return;
        if (s == 0) return;               /* resumes from handle_write */
    }

    if (r == IO_PARTIAL) {
        update_read_phase(c, got_bytes, 0);
        return;
    }

    /* IO_COMPLETE — at least one full request buffered.  Process all
     * pipelined requests in the buffer and send responses as one batch per
     * parse (a single non-blocking writev attempt with EAGAIN fallback). */
    serve_buffered(evfd, c, got_bytes);
}

/* A batch that had parked has finished: write its responses, then
 * carry on with the connection (more buffered requests, bytes that arrived
 * meanwhile, or the close that was waiting). */
static void mux_finish_job(int evfd, evloop_job_t *j);

static void evloop_finish_job(int evfd, evloop_job_t *j) {
    if (j->mux) { mux_finish_job(evfd, j); return; }
    conn_state_t *c = j->c;
    c->busy = 0;
    evloop_settle_job(j);
    int stopping = j->ctx->stopping;
    int st = respond_job(evfd, j);
    free(j);
    if (st != RB_CONTINUE) return;
    if (stopping) { close_conn(evfd, c); return; }
    if (c->read_pending || (c->tls && mts_has_input(c->tls))) {
        c->read_pending = 0;
        handle_read(evfd, c);
        return;
    }
    serve_buffered(evfd, c, 0);
}

/* Run what this loop hosts that is runnable, then write every batch that
 * finished.  Returns 1 if hosted procs are runnable again (poll, don't
 * block). */
static int evloop_run_hosted(int evfd) {
    evloop_ctx_t *x = tl_evctx;
    if (!x) return 0;
    int more = march_sched_host_run(x->host);
    pthread_mutex_lock(&x->mu);
    evloop_job_t *list = x->done_head;
    x->done_head = x->done_tail = NULL;
    x->signalled = 0;
    pthread_mutex_unlock(&x->mu);
    while (list) {
        evloop_job_t *j = list;
        list = j->next;
        x->outstanding--;
        evloop_finish_job(evfd, j);
    }
    return more;
}

/* An EOF or error event: close now, or once a running batch is back. */
static void evloop_close_event(int evfd, conn_state_t *c) {
    if (c->busy) { c->close_pending = 1; return; }
    close_conn(evfd, c);
}

/* ── Handle a writable connection ─────────────────────────────────────── */

static void h2_handle_write(int evfd, conn_state_t *c);

static void handle_write(int evfd, conn_state_t *c) {
    if (c->busy) return;  /* Its handler owns writes until the job returns. */
    if (c->h2_mode >= 2) { h2_handle_write(evfd, c); return; }
    if (c->tls) {
        size_t sent = 0;
        io_result_t f = march_tls_flush(c, &sent);
        if (f == IO_PARTIAL) {
            if (sent && mts_is_established(c->tls)) conn_set_phase(c, PH_WRITE);
            return;
        }
        if (f == IO_ERROR) { close_conn(evfd, c); return; }
        if (c->ws_pending) { evloop_ws_handoff(evfd, c); return; }
        if (!c->keep_alive) { close_conn(evfd, c); return; }
        c->phase = CONN_PHASE_READING;
        if (mts_is_established(c->tls)) conn_set_phase(c, PH_IDLE);
        arm_read(evfd, c);
        /* Requests already decrypted, or ciphertext already fed, raise no
         * new readable edge: serve them now. */
        if (c->rbuf_len > 0 || mts_has_input(c->tls)) handle_read(evfd, c);
        return;
    }
    int         pos_before = c->wbuf_pos;
    size_t      len_before = c->wbuf_pos < c->wbuf_count ? c->wbuf[c->wbuf_pos].iov_len : 0;
    io_result_t r = march_send_nonblocking(c);

    if (r == IO_PARTIAL) {
        /* Progress resets the write deadline; a reader that keeps reading,
         * however slowly, is never cut. */
        if (c->wbuf_pos != pos_before ||
            (c->wbuf_pos < c->wbuf_count && c->wbuf[c->wbuf_pos].iov_len != len_before))
            conn_set_phase(c, PH_WRITE);
        return;   /* stay armed for write */
    }

    if (r == IO_ERROR || !c->keep_alive) {
        close_conn(evfd, c);
        return;
    }

    /* The deferred write has drained: release the results it referenced,
     * and the write block (a connection that idles holds none). */
    release_pending(c);

    /* Response sent + keep-alive: back to reading. Pipelined requests that
     * arrived behind the deferred batch are still in rbuf (they used to be
     * discarded here) and raise no new readable edge: serve them now. */
    c->phase     = CONN_PHASE_READING;
    conn_state_write_drained(c);
    conn_set_phase(c, PH_IDLE);
    arm_read(evfd, c);
    if (c->rbuf_len > 0) handle_read(evfd, c);
}

/* ── Jobs of a multiplexed connection ─────────────────────────────────── */
/*
 * HTTP/2 and HTTP/3 requests, taken from their connection (march_http_mux.h) up
 * to EVLOOP_PIPELINE_BATCH at a time as one job, run like an HTTP/1.1 batch
 * (hosted green thread, or inline).  Each result goes back to the connection
 * for its stream as its job finishes, in any order.  When a job parks, the loop
 * takes back the requests it has not started and runs them as a new job (claim
 * flags in evloop_job_t), so a slow handler holds up only its own stream.
 *
 * A handler that fails, or returns a WebSocket upgrade (there is none here),
 * costs its stream a 500 or 501 and nothing else.
 */

static void mux_run_handlers(evloop_job_t *j) {
    for (int i = 0; i < j->n; i++) {
        unsigned char nobody = 0;
        if (!atomic_compare_exchange_strong_explicit(&j->claim[i], &nobody, 1,
                memory_order_acq_rel, memory_order_acquire))
            break;                           /* the loop took the rest back */
        march_incrc_local(j->pipeline);      /* the apply-fn consumes one */
        void *r = march_http_call_request(j->fn, j->pipeline, j->conns[i], NULL);
        j->conns[i]   = NULL;
        j->results[i] = r;
        j->ran        = i + 1;
    }
}

/* Give handler result [r] (NULL: the handler failed) to [m] as the
 * answer on stream [sid], and release it. */
static void mux_answer(march_mux_t *m, uint64_t sid, void *r, int head_only) {
    if (!r) {
        m->ops->respond(m, sid, 500, NULL, 0,
                        (const uint8_t *)"Internal Server Error", 21, head_only);
        return;
    }
    if (result_is_upgrade(r)) {
        m->ops->respond(m, sid, 501, NULL, 0,
                        (const uint8_t *)"Not Implemented", 15, head_only);
        march_http_release_conn(r);
        return;
    }
    int64_t status = *(int64_t *)((char *)r + 72);
    void   *hdrs   = *(void **)((char *)r + 80);
    size_t  n = 0;
    for (void *cur = hdrs; cur && *(int32_t *)((char *)cur + 8) != 0;
         cur = *(void **)((char *)cur + 24))
        n++;
    march_h2_field_t  stackf[32];
    march_h2_field_t *fs = n < 32 ? stackf : malloc((n + 1) * sizeof *fs);
    if (!fs) {
        m->ops->reset(m, sid);
        march_http_release_conn(r);
        return;
    }
    size_t k = 0;
    const char *alt = alt_svc_for(m->say_h3);
    for (void *cur = hdrs; cur && *(int32_t *)((char *)cur + 8) != 0;
         cur = *(void **)((char *)cur + 24)) {
        void *hdr = *(void **)((char *)cur + 16);
        march_string *hn = *(march_string **)((char *)hdr + 16);
        march_string *hv = *(march_string **)((char *)hdr + 24);
        fs[k].name  = hn->data; fs[k].name_len  = (size_t)hn->len;
        fs[k].value = hv->data; fs[k].value_len = (size_t)hv->len;
        if (hn->len == 7 && strncasecmp(hn->data, "alt-svc", 7) == 0) alt = NULL;
        k++;
    }
    if (alt) fs[k++] = (march_h2_field_t){"alt-svc", 7, alt, strlen(alt)};
    march_string *b = *(march_string **)((char *)r + 88);
    int st = status == 0 ? 200 : (status < 0 || status > 999) ? 500 : (int)status;
    m->ops->respond(m, sid, st, fs, k,
                    b ? (const uint8_t *)b->data : NULL, b ? (size_t)b->len : 0,
                    head_only);
    if (fs != stackf) free(fs);
    march_http_release_conn(r);
}

static void mux_job_respond(march_mux_t *m, evloop_job_t *j) {
    for (int i = 0; i < j->n; i++) {
        if (i < j->ran) {
            mux_answer(m, j->sids[i], j->results[i], j->head_only[i]);
        } else if (j->conns[i]) {
            march_http_release_conn(j->conns[i]);
            m->ops->reset(m, j->sids[i]);
        }
    }
}

static void mux_job_release(evloop_job_t *j) {
    for (int i = 0; i < j->n; i++) {
        if (i < j->ran) { if (j->results[i]) march_http_release_conn(j->results[i]); }
        else if (j->conns[i]) march_http_release_conn(j->conns[i]);
    }
}

/* A job of these has a block of its own, not the stack: it may park.  Only
 * the loop thread makes and frees them, so it keeps a few for the next ones
 * (not under ASAN, where reuse would hide a use after free). */
#define MUX_JOBS_KEPT 16
static _Thread_local evloop_job_t *tl_mux_jobs;
static _Thread_local int           tl_mux_njobs;

static void mux_job_free(evloop_job_t *j) {
#ifndef MARCH_ASAN_BUILD
    if (tl_mux_njobs < MUX_JOBS_KEPT) {
        j->next = tl_mux_jobs;
        tl_mux_jobs = j;
        tl_mux_njobs++;
        return;
    }
#endif
    free(j);
}

/* The loop thread is ending. */
static void h2_thread_done(void) {
    while (tl_mux_jobs) {
        evloop_job_t *j = tl_mux_jobs;
        tl_mux_jobs = j->next;
        free(j);
    }
    tl_mux_njobs = 0;
    march_h2_thread_done();
}

/* A fresh job for [m], or NULL. */
static evloop_job_t *mux_job_new(march_mux_t *m) {
    evloop_job_t *j = tl_mux_jobs;
    if (j) { tl_mux_jobs = j->next; tl_mux_njobs--; }
    else if (!(j = malloc(sizeof *j))) return NULL;
    char *clo = (char *)m->pipeline;
    j->next = NULL; j->ctx = tl_evctx; j->c = NULL; j->mux = m;
    j->pipeline = m->pipeline; j->fn = *(closure_fn_t *)(clo + 16);
    j->n = 0; j->ran = 0; j->sent = 0; j->write_failed = 0; j->served = 0;
    atomic_init(&j->state, JOB_RUNNING);
    for (int i = 0; i < EVLOOP_PIPELINE_BATCH; i++) atomic_init(&j->claim[i], 0);
    return j;
}

/* [j] parked: move the requests its green thread has not started into a
 * new job (NULL: none, or no memory, and [j] runs them itself). */
static evloop_job_t *mux_take_back(march_mux_t *m, evloop_job_t *j) {
    evloop_job_t *k = mux_job_new(m);
    if (!k) return NULL;
    int moved = 0;
    for (int i = 0; i < j->n; i++) {
        unsigned char nobody = 0;
        if (!atomic_compare_exchange_strong_explicit(&j->claim[i], &nobody, 2,
                memory_order_acq_rel, memory_order_acquire))
            continue;                        /* started (or done) on the green thread */
        k->sids[moved]      = j->sids[i];
        k->head_only[moved] = j->head_only[i];
        k->conns[moved]     = j->conns[i];
        j->conns[i]         = NULL;
        moved++;
    }
    if (moved == 0) { mux_job_free(k); return NULL; }
    k->n = moved;
    return k;
}

/* See march_http_mux.h. */
int march_mux_start_job(march_mux_t *m) {
    march_h2_request_t *r = m->ops->next_request(m);
    if (!r) return 0;
    evloop_job_t *j = mux_job_new(m);
    if (!j) {
        m->ops->reset(m, r->stream_id);
        march_h2_request_free(r);
        return 1;
    }
    int n = 0;
    while (r) {
        j->sids[n]      = r->stream_id;
        j->head_only[n] = r->head;
        j->conns[n]     = march_conn_from_h2(r, m->sock);
        march_h2_request_free(r);
        if (++n == EVLOOP_PIPELINE_BATCH) break;
        r = m->ops->next_request(m);
    }
    j->n = n;
    int green = tl_evctx && !evloop_inline_handlers();
    while (j) {
        if (green && march_sched_host_spawn(tl_evctx->host, evloop_job_main, j) == 0) {
            int running = JOB_RUNNING;
            if (atomic_compare_exchange_strong_explicit(
                    &j->state, &running, JOB_ASYNC,
                    memory_order_acq_rel, memory_order_acquire)) {
                /* Parked: mux_finish_job answers it.  The rest go on. */
                tl_evctx->outstanding++;
                m->jobs++;
                j = mux_take_back(m, j);
                continue;
            }
            /* JOB_DONE: finished in place (or, released, already). */
        } else {
            mux_run_handlers(j);
        }
        mux_job_respond(m, j);
        mux_job_free(j);
        j = NULL;
    }
    return 1;
}

/* A job that parked is done: answer its streams, then the connection carries on. */
static void mux_finish_job(int evfd, evloop_job_t *j) {
    march_mux_t *m = j->mux;
    m->jobs--;
    if (m->ops->gone(m)) mux_job_release(j);
    else                 mux_job_respond(m, j);
    mux_job_free(j);
    m->ops->job_back(m, evfd);
}

/* ── HTTP/2 ───────────────────────────────────────────────────────────── */
/*
 * A connection that speaks HTTP/2 (h2_mode 2) hands every byte it reads to
 * its engine (c->h2, march_h2_conn.c), which does the framing, HPACK, flow
 * control and validation and queues the complete requests, which run as jobs
 * (above).
 *
 * The connection is never `busy`: it keeps reading (a WINDOW_UPDATE, a
 * reset or a new request can come at any time) and starting jobs while
 * others are parked (c->mux.jobs counts them).  No job starts while the
 * connection's queued output is at the engine's cap
 * (march_h2_conn_output_full); while a write waits for the socket nothing is
 * read (backpressure).
 *
 * Timeouts are the engine's (PH_H2, h2_on_timer), except while a write waits
 * on the socket (PH_WRITE, as HTTP/1.1).
 */

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0    /* SIGPIPE is ignored process-wide by the server */
#endif

/* Send what the engine has queued.  1: all of it is out; 0: the rest waits
 * for writability (the connection is armed for write); -1: closed. */
static int h2_flush(int evfd, conn_state_t *c) {
    size_t len;
    const uint8_t *p = march_h2_conn_output(c->h2, &len);
    int progress = 0;
    if (c->tls) {
        if (len) {
            struct iovec v = { (void *)p, len };
            if (march_tls_write_iov(c, &v, 1) != 0) { close_conn(evfd, c); return -1; }
            march_h2_conn_consume_output(c->h2, len);
        }
        size_t sent = 0;
        io_result_t f = march_tls_flush(c, &sent);
        if (f == IO_COMPLETE) return 1;
        if (f == IO_ERROR) { close_conn(evfd, c); return -1; }
        progress = sent > 0;
    } else {
        size_t off = 0;
        while (off < len) {
            ssize_t n = send(c->fd, p + off, len - off, MSG_NOSIGNAL);
            if (n < 0) {
                if (errno == EINTR) continue;
                if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                close_conn(evfd, c);
                return -1;
            }
            off += (size_t)n;
        }
        march_h2_conn_consume_output(c->h2, off);
        if (off == len) return 1;
        progress = off > 0;
    }
    if (c->phase != CONN_PHASE_WRITING) {
        c->phase = CONN_PHASE_WRITING;
        conn_set_phase(c, PH_WRITE);
        arm_write(evfd, c);
    } else if (progress) {
        conn_set_phase(c, PH_WRITE);      /* a reader that keeps reading is never cut */
    }
    return 0;
}

/* A lingering close (h2_mode 3): read and discard until the peer closes
 * or the phase timer ends it.  Plain recv, even on TLS: nothing more is
 * decrypted. */
static void h2_drain(int evfd, conn_state_t *c) {
    char tmp[16384];
    for (;;) {
        ssize_t n = recv(c->fd, tmp, sizeof tmp, 0);
        if (n > 0) continue;
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        close_conn(evfd, c);                       /* EOF or error */
        return;
    }
}

/* Everything queued is written and the engine is finished: shut our side
 * and linger (see h2_mode in march_http_io.h).  The wait is bounded by
 * header_secs, the shortest client-facing timer; a stopping server gives an
 * idle client that ignores the GOAWAY only H2_STOP_LINGER_MS. */
#define H2_STOP_LINGER_MS 1000
static void h2_linger(int evfd, conn_state_t *c) {
    if (shutdown(c->fd, SHUT_WR) != 0) { close_conn(evfd, c); return; }
    c->h2_mode = 3;
    c->phase = CONN_PHASE_READING;
    conn_set_phase(c, PH_HEADERS);
    if (tl_h2_stopping && g_march_https.header_secs * 1000 > H2_STOP_LINGER_MS)
        conn_set_deadline(c, PH_HEADERS, now_ms() + H2_STOP_LINGER_MS);
    arm_read(evfd, c);
    h2_drain(evfd, c);                             /* bytes already here raise no edge */
}

/* Time the connection: while a write waits on the socket, PH_WRITE (set
 * by h2_flush, progress-based); otherwise the engine's next deadline. */
static void h2_arm_timer(conn_state_t *c) {
    if (c->phase == CONN_PHASE_WRITING) return;
    int64_t d = march_h2_conn_deadline(c->h2);
    if (d <= 0) { c->timed_phase = PH_NONE; tw_unlink(c); return; }
    conn_set_deadline(c, PH_H2, d);
}

/* Bytes the connection still holds outside the engine (TLS records). */
static size_t h2_held_out(const conn_state_t *c) {
    return c->tls && c->cout_len > c->cout_pos ? c->cout_len - c->cout_pos : 0;
}

/* Write what is queued, run what is ready, until neither moves; close a
 * connection the engine is finished with. */
static void h2_pump(int evfd, conn_state_t *c) {
    for (;;) {
        int f = h2_flush(evfd, c);
        if (f < 0) return;                         /* closed (or closing) */
        if (f == 1 && march_h2_conn_done(c->h2)) { h2_linger(evfd, c); return; }
        if (march_h2_conn_output_full(c->h2, h2_held_out(c))) break;
        if (!march_mux_start_job(&c->mux)) break;
    }
    h2_arm_timer(c);
    if (c->phase == CONN_PHASE_READING && c->read_more) { c->read_more = 0; rearm_read(evfd, c); }
}

/* A PH_H2 deadline passed: let the engine act on it. */
static void h2_on_timer(int evfd, conn_state_t *c) {
    if (c->h2_mode != 2 || !c->h2 || c->close_pending) { close_conn(evfd, c); return; }
    if (march_h2_conn_tick(c->h2)) { close_conn(evfd, c); return; }   /* output stalled */
    h2_pump(evfd, c);
}

static void h2_handle_read(int evfd, conn_state_t *c) {
    if (c->close_pending) return;                  /* waiting on its jobs to close */
    if (c->h2_mode == 3) { h2_drain(evfd, c); return; }
    io_result_t r = march_recv_raw(c);
    if (r == IO_ERROR) { close_conn(evfd, c); return; }
    if (c->h2_mode == 1) {
        if (c->tls) {
            int s = tls_send_or_defer(evfd, c, 1);   /* handshake messages */
            if (s <= 0) return;                     /* closed, or resumes from handle_write */
            if (!mts_is_established(c->tls)) return; /* still PH_HANDSHAKE */
            c->h2_mode = mts_protocol(c->tls) == MTS_PROTO_H2 ? 2 : 0;
        } else {
            /* Cleartext: the HTTP/2 preface, compared as it arrives; the
             * first byte that differs makes this HTTP/1.1. */
            size_t k = c->rbuf_len < MARCH_H2_PREFACE_LEN ? c->rbuf_len : MARCH_H2_PREFACE_LEN;
            if (k == 0) return;
            if (memcmp(c->rbuf, MARCH_H2_PREFACE, k) != 0) c->h2_mode = 0;
            else if (k == MARCH_H2_PREFACE_LEN) c->h2_mode = 2;
            else { if (c->timed_phase != PH_HEADERS) conn_set_phase(c, PH_HEADERS); return; }
        }
        if (c->h2_mode == 0) {
            if (!protos_has(c->protos, MTS_PROTO_HTTP1)) { close_conn(evfd, c); return; }
            handle_read(evfd, c);                   /* the HTTP/1.1 path, rbuf as read */
            return;
        }
    }
    if (!c->h2) {
        march_h2_config_t cfg;
        march_h2_config_default(&cfg, march_http_max_request(), c->tls != NULL);
        cfg.now_ms      = now_ms;
        cfg.header_ms   = (int64_t)g_march_https.header_secs * 1000;
        cfg.progress_ms = (int64_t)g_march_https.progress_secs * 1000;
        cfg.idle_ms     = (int64_t)g_march_https.idle_secs * 1000;
        c->h2 = march_h2_conn_new(&cfg);
        if (!c->h2) { close_conn(evfd, c); return; }
        conn_make_sock(c);
        c->mux.ops = &h2_mux_ops;
        c->mux.pipeline = c->pipeline;
        c->mux.sock = c->sock;
        c->mux.say_h3 = c->h3;
        h2_conn_link(c);
    }
    if (c->rbuf_len) {
        /* A failed connection has its GOAWAY queued: h2_pump sends it and
         * closes. */
        (void)march_h2_conn_feed(c->h2, (const uint8_t *)c->rbuf, c->rbuf_len);
        c->rbuf_len = 0;
    }
    h2_pump(evfd, c);
}

static void h2_handle_write(int evfd, conn_state_t *c) {
    if (c->close_pending) return;
    if (c->h2_mode == 3) { h2_drain(evfd, c); return; }
    int s = h2_flush(evfd, c);
    if (s <= 0) return;
    c->phase = CONN_PHASE_READING;
    arm_read(evfd, c);
    /* Ciphertext already fed raises no new readable edge. */
    if (c->tls && mts_has_input(c->tls)) { h2_handle_read(evfd, c); return; }
    h2_pump(evfd, c);
}

/* ── What HTTP/2's jobs call (march_http_mux.h) ── */

static conn_state_t *h2_of(const march_mux_t *m) {
    return (conn_state_t *)((char *)m - offsetof(conn_state_t, mux));
}
static march_h2_request_t *h2_mux_next(march_mux_t *m) {
    return march_h2_conn_next_request(h2_of(m)->h2);
}
static void h2_mux_respond(march_mux_t *m, uint64_t sid, int status,
                           const march_h2_field_t *fields, size_t nfields,
                           const uint8_t *body, size_t body_len, int head_only) {
    march_h2_conn_respond(h2_of(m)->h2, (uint32_t)sid, status, fields, nfields,
                          body, body_len, head_only);
}
static void h2_mux_reset(march_mux_t *m, uint64_t sid) {
    march_h2_conn_reset(h2_of(m)->h2, (uint32_t)sid, MARCH_H2_INTERNAL_ERROR);
}
static int h2_mux_gone(const march_mux_t *m) { return h2_of(m)->close_pending; }

static void h2_job_back(march_mux_t *m, int evfd) {
    conn_state_t *c = h2_of(m);
    if (c->close_pending) {
        if (m->jobs == 0) close_conn(evfd, c);
        return;
    }
    if (c->h2_mode == 3) return;                   /* lingering: the answers were dropped */
    if (c->tls && mts_has_input(c->tls)) { h2_handle_read(evfd, c); return; }
    h2_pump(evfd, c);
}

static const march_mux_ops_t h2_mux_ops = {
    h2_mux_next, h2_mux_respond, h2_mux_reset, h2_mux_gone, h2_job_back,
};

/* The server is stopping: tell every HTTP/2 client (GOAWAY, naming the last
 * stream that will be answered).  A connection that owes nothing ends now
 * (h2_pump lingers); the others go on until their streams are answered. */
static void h2_stop_all(int evfd) {
    tl_h2_stopping = 1;
    for (conn_state_t *c = tl_h2_conns, *next; c; c = next) {
        next = c->h2_next;                         /* c may close; next cannot */
        if (c->close_pending) continue;
        if (c->h2_mode == 3) {                     /* lingering already: not for long */
            conn_set_deadline(c, PH_HEADERS, now_ms() + H2_STOP_LINGER_MS);
            continue;
        }
        march_h2_conn_shutdown(c->h2, MARCH_H2_NO_ERROR);
        h2_pump(evfd, c);
    }
}

/* Out of time: close what is left.  One whose handlers are still parked
 * closes when they are back. */
static void h2_close_all(int evfd) {
    for (conn_state_t *c = tl_h2_conns, *next; c; c = next) {
        next = c->h2_next;
        close_conn(evfd, c);
    }
}

/* Watch HTTP/3's UDP socket, and what wakes its host.  Level-triggered: a turn
 * may leave datagrams in the socket. */
static void evloop_watch_h3(int evfd, const march_h3_host_t *h) {
    int fd[2];
    g_march_h3_ops->fds(h, fd);
    for (int i = 0; i < 2; i++) {
        if (fd[i] < 0) continue;
#if EVLOOP_USE_KQUEUE
        struct kevent ev;
        EV_SET(&ev, fd[i], EVFILT_READ, EV_ADD, 0, 0, EVLOOP_H3);
        kevent(evfd, &ev, 1, NULL, 0, NULL);
#elif EVLOOP_USE_EPOLL
        struct epoll_event ev;
        ev.events   = EPOLLIN;
        ev.data.ptr = EVLOOP_H3;
        epoll_ctl(evfd, EPOLL_CTL_ADD, fd[i], &ev);
#endif
    }
}

/* Give HTTP/3 its turn, after the finished jobs have answered.  How long the
 * loop may wait, at most [cap_ms]: QUIC's timers are finer than the wheel. */
static int h3_wait_ms(march_h3_host_t *h, int cap_ms) {
    if (!h) return cap_ms;
    if (g_march_h3_ops->turn(h)) return 0;
    uint64_t d = g_march_h3_ops->deadline(h), now = march_mono_ns();
    if (d <= now) return 0;
    if (d - now >= (uint64_t)cap_ms * 1000000) return cap_ms;
    return (int)((d - now + 999999) / 1000000);
}

/* Watch listener [k]'s socket for incoming connections (nothing for -1). */
static void evloop_watch_listener(int evfd, int fd, int k) {
    if (fd < 0) return;
#if EVLOOP_USE_KQUEUE
    (void)k;
    struct kevent lev;
    EV_SET(&lev, fd, EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, NULL);
    kevent(evfd, &lev, 1, NULL, 0, NULL);
#elif EVLOOP_USE_EPOLL
    struct epoll_event lev;
    lev.events   = EPOLLIN | EPOLLET;
    lev.data.ptr = EVLOOP_LISTENER_TAG(k);
    epoll_ctl(evfd, EPOLL_CTL_ADD, fd, &lev);
#endif
}

/* ── Event loop (one per thread) ──────────────────────────────────────── */

static void *evloop_run(void *arg) {
    evloop_thread_arg_t *targ = (evloop_thread_arg_t *)arg;
    int nl = targ->n;
    evloop_listener_t ls[EVLOOP_MAX_LISTENERS];
    memcpy(ls, targ->l, sizeof(evloop_listener_t) * (size_t)nl);
    march_h3_host_t *h3 = targ->h3;
    free(targ);

    /* This OS thread runs compiled March code outside the scheduler — force
     * atomic "local" refcounts so concurrent evloop threads don't race on
     * shared closures/constants (pipeline closure, string literals). */
    march_rc_set_thread_concurrent(1);

#if EVLOOP_USE_KQUEUE
    int evfd = kqueue();
    if (evfd < 0) {
        fprintf(stderr, "march: kqueue() failed: %s\n", strerror(errno));
        for (int k = 0; k < nl; k++) if (ls[k].fd >= 0) close(ls[k].fd);
        return NULL;
    }

    /* Register the listeners for read events. */
    for (int k = 0; k < nl; k++) evloop_watch_listener(evfd, ls[k].fd, k);

    struct kevent events[EVLOOP_MAX_EVENTS];
#elif EVLOOP_USE_EPOLL
    int evfd = epoll_create1(EPOLL_CLOEXEC);
    if (evfd < 0) {
        fprintf(stderr, "march: epoll_create1() failed: %s\n", strerror(errno));
        for (int k = 0; k < nl; k++) if (ls[k].fd >= 0) close(ls[k].fd);
        return NULL;
    }

    for (int k = 0; k < nl; k++) evloop_watch_listener(evfd, ls[k].fd, k);

    struct epoll_event events[EVLOOP_MAX_EVENTS];
#endif

    /* Handlers as green threads hosted here (NULL: inline).  Hosted code is
     * green-thread code, so this thread reads reclaimable structures the
     * way a scheduler thread does: quiescent at the top of every turn,
     * offline while it waits (march_reclaim.h). */
    tl_evctx = evloop_inline_handlers() ? NULL : evloop_ctx_new(evfd);
    if (tl_evctx) march_reclaim_sched_attach();
    if (h3) evloop_watch_h3(evfd, h3);
    int hosted_runnable = 0;   /* poll without blocking: procs are runnable */

    /* ── Main event loop ──────────────────────────────────────────── */
    while (!atomic_load_explicit(&g_http_shutdown, memory_order_relaxed)) {
        if (tl_evctx) march_reclaim_quiescent();
        /* Bootstrap mode: bind the TLS listeners once a certificate exists
         * (checked at least once a second, the loop's longest wait). */
        if (!march_https_awaiting_cert()) {
            for (int k = 0; k < nl; k++) {
                if (ls[k].fd >= 0 || !ls[k].tls) continue;
                ls[k].fd = create_reuseport_listener(ls[k].port);
                evloop_watch_listener(evfd, ls[k].fd, k);
            }
        }

        int wait_ms = h3_wait_ms(h3, tw_wait_ms(1000));
        if (hosted_runnable) wait_ms = 0;
        if (wait_ms > 0) march_http_maybe_release_memory();
        if (tl_evctx && wait_ms > 0) march_reclaim_offline();
#if EVLOOP_USE_KQUEUE
        struct timespec ts = { .tv_sec = wait_ms / 1000,
                               .tv_nsec = (long)(wait_ms % 1000) * 1000000L };
        int nev = kevent(evfd, NULL, 0, events, EVLOOP_MAX_EVENTS, &ts);
#elif EVLOOP_USE_EPOLL
        int nev = epoll_wait(evfd, events, EVLOOP_MAX_EVENTS, wait_ms);
#endif
        int wait_errno = errno;
        if (tl_evctx && wait_ms > 0) march_reclaim_online();

        if (nev < 0) {
            if (wait_errno == EINTR) {
                hosted_runnable = evloop_run_hosted(evfd);
                sweep_deadlines(evfd);
                continue;
            }
            break;
        }

        for (int i = 0; i < nev; i++) {
#if EVLOOP_USE_KQUEUE
            int            ident = (int)events[i].ident;
            conn_state_t  *c     = (conn_state_t *)events[i].udata;

            int lk = -1;
            for (int k = 0; k < nl; k++) if (ls[k].fd >= 0 && ident == ls[k].fd) { lk = k; break; }
            if (lk >= 0) {
                accept_connections(&ls[lk], evfd);
                continue;
            }
            if (events[i].filter == EVFILT_USER || (void *)c == EVLOOP_H3)
                continue;                 /* hosted procs, HTTP/3: run below */

            if (events[i].flags & (EV_EOF | EV_ERROR)) {
                if (c) evloop_close_event(evfd, c);
                continue;
            }

            if (!c) continue;

            if (events[i].filter == EVFILT_READ) {
                handle_read(evfd, c);
            } else if (events[i].filter == EVFILT_WRITE) {
                handle_write(evfd, c);
            }
#elif EVLOOP_USE_EPOLL
            conn_state_t *c = (conn_state_t *)events[i].data.ptr;

            if ((uintptr_t)c >= EVLOOP_LISTENER_TAG_BASE
                    && (uintptr_t)c < EVLOOP_LISTENER_TAG_BASE + (uintptr_t)nl) {
                int lk = (int)((uintptr_t)c - EVLOOP_LISTENER_TAG_BASE);
                accept_connections(&ls[lk], evfd);
                continue;
            }
            if ((void *)c == EVLOOP_H3) continue;
            if (c == EVLOOP_WAKE) {       /* hosted procs: run below */
                uint64_t v;
                (void)!read(tl_evctx->wake_fd, &v, sizeof v);
                continue;
            }

            uint32_t ev = events[i].events;
            if (ev & (EPOLLERR | EPOLLHUP)) {
                evloop_close_event(evfd, c);
                continue;
            }

            if (ev & EPOLLIN) {
                handle_read(evfd, c);
            }
            if (ev & EPOLLOUT) {
                handle_write(evfd, c);
            }
#endif
        }
        /* Resume the handlers whose waits are over (and write the batches
         * that finished) before the deadline sweep: a busy connection is
         * untimed, and one that just went back to reading is timed again. */
        hosted_runnable = evloop_run_hosted(evfd);
        sweep_deadlines(evfd);
    }

    /* Shutting down.  No more connections: a client gets another loop or a
     * refusal, not a connection nobody will serve. */
    for (int k = 0; k < nl; k++) if (ls[k].fd >= 0) { close(ls[k].fd); ls[k].fd = -1; }

    /* Batches still parked finish (an inline handler held the loop until it
     * returned, too), and their responses are written.  An HTTP/1.1
     * connection then closes, and its other events are no longer served.  An
     * HTTP/2 one needs its events until the end: an answer larger than the
     * client's window waits for WINDOW_UPDATE frames, and closing with frames
     * unread would reset the connection under the answer.  The clients get
     * progress_secs for that once the last handler is back. */
    if (tl_evctx) tl_evctx->stopping = 1;
    h2_stop_all(evfd);
    if (h3) g_march_h3_ops->stop(h3);
    int64_t give_up = 0;
    for (;;) {
        int parked = tl_evctx && (march_sched_host_live(tl_evctx->host) > 0
                                  || tl_evctx->outstanding > 0);
        if (!parked) {
            if (!tl_h2_conns && (!h3 || g_march_h3_ops->idle(h3))) break;
            if (!give_up) give_up = now_ms() + (int64_t)g_march_https.progress_secs * 1000;
            if (now_ms() >= give_up) { h2_close_all(evfd); break; }
        }
        if (tl_evctx) march_reclaim_quiescent();
        int wait_ms = h3_wait_ms(h3, tw_wait_ms(100));
        if (hosted_runnable) wait_ms = 0;
        if (tl_evctx && wait_ms > 0) march_reclaim_offline();
#if EVLOOP_USE_KQUEUE
        struct timespec ts = { 0, (long)wait_ms * 1000000L };
        int nev = kevent(evfd, NULL, 0, events, EVLOOP_MAX_EVENTS, &ts);
#elif EVLOOP_USE_EPOLL
        int nev = epoll_wait(evfd, events, EVLOOP_MAX_EVENTS, wait_ms);
#endif
        if (tl_evctx && wait_ms > 0) march_reclaim_online();
        for (int i = 0; i < nev; i++) {
#if EVLOOP_USE_KQUEUE
            conn_state_t *c = (conn_state_t *)events[i].udata;
            if (events[i].filter == EVFILT_USER || (void *)c == EVLOOP_H3 || !c || !c->h2) continue;
            if (events[i].flags & (EV_EOF | EV_ERROR)) close_conn(evfd, c);
            else if (events[i].filter == EVFILT_READ) handle_read(evfd, c);
            else if (events[i].filter == EVFILT_WRITE) handle_write(evfd, c);
#elif EVLOOP_USE_EPOLL
            conn_state_t *c = (conn_state_t *)events[i].data.ptr;
            if ((void *)c == EVLOOP_H3) continue;
            if (c == EVLOOP_WAKE) {
                uint64_t v;
                (void)!read(tl_evctx->wake_fd, &v, sizeof v);
                continue;
            }
            if ((uintptr_t)c >= EVLOOP_LISTENER_TAG_BASE
                    && (uintptr_t)c < EVLOOP_LISTENER_TAG_BASE + (uintptr_t)nl) continue;
            if (!c->h2) continue;
            uint32_t ev = events[i].events;
            if (ev & (EPOLLERR | EPOLLHUP)) close_conn(evfd, c);
            else if (ev & EPOLLIN) handle_read(evfd, c);
            else if (ev & EPOLLOUT) handle_write(evfd, c);
#endif
        }
        hosted_runnable = evloop_run_hosted(evfd);
        sweep_deadlines(evfd);
    }
    if (h3) g_march_h3_ops->close(h3);
    if (tl_evctx) march_reclaim_sched_detach();
    evloop_ctx_close(tl_evctx);
    tl_evctx = NULL;
    h2_thread_done();
    conn_state_thread_done();
    free(tl_tw);                             /* every connection is closed */
    tl_tw = NULL;
    close(evfd);
    return NULL;
}

/* ── Public API: start the event-loop server ──────────────────────────── */

typedef struct {
    pthread_t *threads;
    int        nthreads;
    int        port;
    void      *pipeline;
    int        started;    /* out */
} evloop_spawn_t;

/* HTTP/3's threads, on UDP with the server's port number: as many as TCP has,
 * or fewer (march_h3_host.c).  Like an extra port, one that cannot start is
 * reported, and the server goes on without it: clients have HTTP/2 and
 * HTTP/1.1. */
static void evloop_spawn_h3(evloop_spawn_t *s) {
    march_h3_host_t **hosts = calloc((size_t)s->nthreads, sizeof *hosts);
    int n = hosts ? g_march_h3_ops->open(s->port, s->pipeline, s->nthreads, hosts) : 0;
    int up = 0, err = errno;
    for (int i = 0; i < n; i++) {
        evloop_thread_arg_t *arg = calloc(1, sizeof *arg);
        int rc = ENOMEM;
        if (arg) {
            arg->h3 = hosts[i];
            rc = pthread_create(&s->threads[s->started], NULL, evloop_run, arg);
        }
        if (rc == 0) { s->started++; up++; continue; }
        g_march_h3_ops->close(hosts[i]);
        free(arg);
        err = rc;
    }
    free(hosts);
    if (!up) {
        fprintf(stderr, "march: HTTP/3 on UDP port %d failed: %s\n", s->port, strerror(err));
        return;
    }
    fprintf(stderr, "march: HTTP/3 on UDP port %d (%d thread%s)\n", s->port, up, up == 1 ? "" : "s");
    if (s->port > 0) {                       /* 0: any port, and not TCP's */
        static char v[16];
        snprintf(v, sizeof v, "h3=\":%d\"", s->port);
        atomic_store_explicit(&g_alt_svc, v, memory_order_release);
    }
}

/* Open the listeners and start the event-loop threads.  Runs on the
 * scheduler's NATIVE stack (march_sched_run_on_sched_stack): the caller,
 * march_http_server_listen, is a green thread, and under ASAN pthread_create
 * runs with every signal blocked, so a lazy green-stack growth fault inside
 * it is fatal (silent exit 139; see march_sched_getaddrinfo's resolver spawn
 * in march_scheduler.c). */
static void evloop_spawn_all(void *argp) {
    evloop_spawn_t *s = (evloop_spawn_t *)argp;
    s->started = 0;
    int bootstrap = march_https_awaiting_cert();
    for (int i = 0; i < s->nthreads; i++) {
        evloop_thread_arg_t *arg = malloc(sizeof(evloop_thread_arg_t));
        if (!arg) continue;
        /* [0] the main port; then the extra listeners, in the order added. */
        arg->n = 0;
        arg->h3 = NULL;
        evloop_listener_t *m = &arg->l[arg->n++];
        m->port = s->port; m->tls = g_march_https.tls;
        m->protos = g_march_https.main_protos; m->pipeline = s->pipeline;
        m->h3 = m->tls;
        for (int k = 0; k < g_march_https.nlisteners; k++) {
            const march_http_listener_t *x = &g_march_https.listeners[k];
            evloop_listener_t *e = &arg->l[arg->n++];
            e->port = x->port; e->tls = x->tls; e->protos = x->protos; e->pipeline = x->pipeline;
            e->h3 = 0;
        }
        /* Bind now, except a TLS listener while no certificate exists: the
         * loop binds it once one is installed. */
        int ok = 1;
        for (int k = 0; k < arg->n; k++) {
            evloop_listener_t *e = &arg->l[k];
            e->fd = (e->tls && bootstrap) ? -1 : create_reuseport_listener(e->port);
            if (e->fd < 0 && !(e->tls && bootstrap)) {
                fprintf(stderr, "march: SO_REUSEPORT listener[%d] on port %d failed: %s\n",
                        i, e->port, strerror(errno));
                /* The main port is the server: without it this thread is
                 * useless.  An extra port that fails is reported and left. */
                if (k == 0) ok = 0;
            }
        }
        if (!ok) {
            for (int k = 0; k < arg->n; k++) if (arg->l[k].fd >= 0) close(arg->l[k].fd);
            free(arg);
            continue;
        }
        if (pthread_create(&s->threads[s->started], NULL, evloop_run, arg) != 0) {
            fprintf(stderr, "march: evloop thread[%d] create failed: %s\n",
                    i, strerror(errno));
            for (int k = 0; k < arg->n; k++) if (arg->l[k].fd >= 0) close(arg->l[k].fd);
            free(arg);
            continue;
        }
        s->started++;
    }
    if (g_march_https.http3 && s->started > 0) evloop_spawn_h3(s);
}

void march_evloop_server_listen(int port, void *pipeline) {
    /* One loop per CPU this process may use, not per CPU of the machine: in a
     * container held to 4 of 14, 14 loops took turns on the 4 and p99 was
     * several times that of 4 loops. */
    int nthreads = march_sched_usable_cpus();
    /* MARCH_HTTP_EVLOOP_THREADS: a fixed loop-thread count (tests use 1 to
     * show that one slow client never stalls the others on its thread). */
    const char *nt = getenv("MARCH_HTTP_EVLOOP_THREADS");
    if (nt && atoi(nt) > 0) nthreads = atoi(nt);

    fprintf(stderr, "march: event-loop server starting on port %d%s "
            "(%d threads, SO_REUSEPORT)\n", port,
            g_march_https.tls ? " (HTTPS)" : "", nthreads);
    for (int k = 0; k < g_march_https.nlisteners; k++) {
        const march_http_listener_t *x = &g_march_https.listeners[k];
        fprintf(stderr, "march: %s listener on port %d\n",
                x->tls ? "HTTPS" : "plain HTTP", x->port);
    }

    pthread_t *threads = malloc(sizeof(pthread_t) * (size_t)nthreads * 2);   /* + HTTP/3's */
    if (!threads) {
        fprintf(stderr, "march: thread alloc failed\n");
        return;
    }

    evloop_spawn_t spawn = { threads, nthreads, port, pipeline, 0 };
    march_sched_run_on_sched_stack(evloop_spawn_all, &spawn);
    int started = spawn.started;

    if (started == 0) {
        fprintf(stderr, "march: no event-loop threads started — falling back\n");
        free(threads);
        return;
    }

    fprintf(stderr, "march: %d event-loop threads running\n", started);
    /* Every listener is bound by now (evloop_spawn_all binds before it
     * starts each thread). */
    march_http_signal_ready();

    /* Wait for all threads to exit (on shutdown signal), parked: a plain
     * pthread_join here held this scheduler thread for the life of the
     * server, and on a one-CPU machine (one scheduler) nothing a handler
     * started on the scheduler -- Task.async, an actor call -- ever ran
     * (see march_sched_join_threads). */
    march_sched_join_threads(threads, started);
    /* The loops are gone; end the WebSocket handlers still parked on their
     * sockets, or the program would not exit until every client left. */
    march_ws_wake_all();

    free(threads);
    fprintf(stderr, "march: event-loop server stopped\n");
}
