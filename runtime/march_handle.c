/* march_handle.c — the handle box (ocap phase 2, spec §6).
 *
 * A handle is "a reference-counted box holding the descriptor and a closed
 * flag" (spec §6): the runtime form of File.Handle, File.Dir, Socket,
 * Listener and Process (and of the opaque Udp/Tls types over a Socket box).
 *
 *   [rc 0][tag=MARCH_HANDLE_TAG 8][pad=kind 12][raw 16][aux 24][state 32][- 40]
 *
 * The state word is one _Atomic int64:
 *   bit 0      CLOSED    no new use may enter
 *   bit 1      RELEASED  the descriptor has been released (or detached)
 *   bits 2..   in-flight count, in units of IN_ONE
 * Every transition is a CAS loop.  RELEASED is set by exactly one CAS, the one
 * that finds (CLOSED, in-flight 0, not RELEASED) — from close, from the leave
 * that drains the last use, or (for a box dropped unclosed) from the
 * destructor — so the descriptor is released exactly once, and never while a
 * use is in flight (a use cannot see a reused descriptor number).
 *
 * close itself takes an in-flight reference in the same CAS that sets CLOSED,
 * shuts a socket down under that reference, and then leaves: shutdown must
 * not run on a descriptor a concurrent last leave has already released.
 *
 * Waking a parked user.  A task blocked in recv/accept on the descriptor is
 * inside a use (in flight), parked on the scheduler's poller.  close wakes it
 * two ways: shutdown(SHUT_RDWR), which is enough on Linux, and
 * march_sched_fdwait_cancel, which is what works on macOS too (there,
 * shutdown on a listening socket or an unconnected UDP socket fails with
 * ENOTCONN and its kqueue filter never fires).  The cancellation lasts until
 * the release, which forgets it (march_sched_fdwait_forget) just before
 * close(fd), so a reused descriptor number never inherits it.  A TLS
 * connection's wait is on its TCP fd (aux); close cancels it and shuts down
 * only its READ side, and only when another use is in flight, so a plain
 * close still lets the release send close_notify (SSL_shutdown) and a write
 * after shutdown cannot raise SIGPIPE.
 *
 * The box stays a core file: the closers that live in optional runtime files
 * (march_udp.c, march_tls.c) register themselves (march_handle_set_releaser)
 * from a constructor, so a program without the HTTP/TLS stack still links.
 * A TLS or TLS_CTX box with no registered closer is fatal at release: it can
 * only exist in a link that left out march_tls.c, and silently leaking the
 * SSL object would hide that. */
#include "march_runtime.h"
#include "march_reclaim.h"
#include "march_scheduler.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

/* march_scheduler.c.  Weak, so a test link that leaves the scheduler out
 * still links; every real link (core role) has it. */
#pragma weak march_sched_fdwait_cancel
#pragma weak march_sched_fdwait_forget
#pragma weak march_sched_fdwait_own
#pragma weak march_sched_current
#pragma weak march_sched_park_self_until
#pragma weak march_now_ms
#pragma weak march_sched_auth_state

/* The descriptor a box of [kind] owns and can cancel waits on, or -1. */
static inline int64_t owned_fd(int64_t kind, int64_t raw, int64_t aux) {
    switch (kind) {
    case MARCH_HANDLE_TCP: case MARCH_HANDLE_LISTENER: case MARCH_HANDLE_UDP: return raw;
    case MARCH_HANDLE_TLS: return aux;
    default: return -1;
    }
}
static inline void fd_own(int64_t fd, int owned) {
    if (march_sched_fdwait_own && fd >= 0) march_sched_fdwait_own((int)fd, owned);
}

static inline void fd_cancel_waits(int64_t fd) {
    if (march_sched_fdwait_cancel && fd >= 0) march_sched_fdwait_cancel((int)fd);
}
static inline void fd_forget_cancel(int64_t fd) {
    if (march_sched_fdwait_forget && fd >= 0) march_sched_fdwait_forget((int)fd);
}

#define ST_CLOSED   ((int64_t)1)
#define ST_RELEASED ((int64_t)2)
#define IN_ONE      ((int64_t)4)
#define IN_MASK     (~(int64_t)3)

void (*march_handle_test_release_hook)(int64_t kind, int64_t raw, int64_t aux) = NULL;

#define MARCH_HANDLE_MAX_KIND MARCH_HANDLE_QUIC_RECV
static void (*_Atomic g_releasers[MARCH_HANDLE_MAX_KIND + 1])(int64_t raw, int64_t aux);
static void (*_Atomic g_cancellers[MARCH_HANDLE_MAX_KIND + 1])(int64_t raw, int64_t aux);

void march_handle_set_releaser(int64_t kind, void (*fn)(int64_t raw, int64_t aux)) {
    if (kind < 1 || kind > MARCH_HANDLE_MAX_KIND) return;
    atomic_store_explicit(&g_releasers[kind], fn, memory_order_release);
}

void march_handle_set_canceller(int64_t kind, void (*fn)(int64_t raw, int64_t aux)) {
    if (kind < 1 || kind > MARCH_HANDLE_MAX_KIND) return;
    atomic_store_explicit(&g_cancellers[kind], fn, memory_order_release);
}

/* Frees a TCP_BORROWED box's spare. Registered by march_http.c rather than
 * referenced as a weak symbol: harnesses link this file without march_http.c,
 * and ld64 rejects an undefined symbol even under #pragma weak. */
static void (*_Atomic g_spare_free)(void *spare);

void march_handle_set_spare_free(void (*fn)(void *spare)) {
    atomic_store_explicit(&g_spare_free, fn, memory_order_release);
}

static inline int32_t h_kind(void *h)        { return ((march_hdr *)h)->pad; }
static inline int64_t h_raw(void *h)         { return *(int64_t *)((char *)h + 16); }
static inline int64_t h_auxv(void *h)        { return *(int64_t *)((char *)h + 24); }
static inline _Atomic int64_t *h_state(void *h) {
    return (_Atomic int64_t *)((char *)h + 32);
}

__attribute__((noinline, cold, noreturn))
static void handle_fatal(const char *what, void *h, int64_t want) {
    char why[160];
    if (IS_HEAP_PTR(h) && ((march_hdr *)h)->tag == MARCH_HANDLE_TAG)
        snprintf(why, sizeof why, "march: handle %s: a %s box used as %s",
                 what, march_handle_kind_name(h_kind(h)), march_handle_kind_name(want));
    else
        snprintf(why, sizeof why, "march: handle %s: not a handle box (%p)", what, h);
    fprintf(stderr, "%s\n", why);
    march_abort(why);
    __builtin_unreachable();
}

static inline void check_box(void *h, const char *what) {
    if (__builtin_expect(!IS_HEAP_PTR(h) || ((march_hdr *)h)->tag != MARCH_HANDLE_TAG, 0))
        handle_fatal(what, h, 0);
}

const char *march_handle_kind_name(int64_t kind) {
    switch (kind) {
    case MARCH_HANDLE_FILE:         return "File.Handle";
    case MARCH_HANDLE_DIR:          return "File.Dir";
    case MARCH_HANDLE_TCP:          return "Socket";
    case MARCH_HANDLE_TCP_BORROWED: return "Socket";
    case MARCH_HANDLE_LISTENER:     return "Listener";
    case MARCH_HANDLE_UDP:          return "Udp.UdpSocket";
    case MARCH_HANDLE_TLS:          return "Tls.TlsConn";
    case MARCH_HANDLE_TLS_CTX:      return "Tls.TlsCtx";
    case MARCH_HANDLE_PROCESS:      return "Process";
    case MARCH_HANDLE_QUIC_ENDPOINT: return "Quic.QuicEndpoint";
    case MARCH_HANDLE_QUIC_CONN:    return "Quic.QuicConnection";
    case MARCH_HANDLE_QUIC_SEND:    return "Quic.QuicSendStream";
    case MARCH_HANDLE_QUIC_RECV:    return "Quic.QuicRecvStream";
    default:                        return "Handle?";
    }
}

__attribute__((noinline, cold, noreturn))
static void missing_releaser(int64_t kind) {
    char why[160];
    snprintf(why, sizeof why,
             "march: handle release: no closer registered for a %s box "
             "(is its runtime file linked?)", march_handle_kind_name(kind));
    fprintf(stderr, "%s\n", why);
    march_abort(why);
    __builtin_unreachable();
}

static void release_kind(int64_t kind, int64_t raw, int64_t aux) {
    void (*fn)(int64_t, int64_t) =
        (kind >= 1 && kind <= MARCH_HANDLE_MAX_KIND)
            ? atomic_load_explicit(&g_releasers[kind], memory_order_acquire) : NULL;
    switch (kind) {
    case MARCH_HANDLE_FILE:
        march_file_close((void *)(intptr_t)raw);
        break;
    case MARCH_HANDLE_DIR:
        close((int)raw);
        break;
    case MARCH_HANDLE_TCP:
    case MARCH_HANDLE_LISTENER:
        /* march_tcp_close (march_http.c) is exactly close(fd); calling it
         * would make this core file need the HTTP stack to link. */
        fd_forget_cancel(raw);
        close((int)raw);
        break;
    case MARCH_HANDLE_UDP:
        fd_forget_cancel(raw);
        if (fn) fn(raw, aux); else close((int)raw);   /* march_udp_close */
        break;
    case MARCH_HANDLE_TLS:
        if (!fn) missing_releaser(kind);
        fn(raw, aux);                                  /* march_tls_close */
        fd_forget_cancel(aux);
        close((int)aux);                               /* its TCP fd */
        break;
    case MARCH_HANDLE_TLS_CTX:
        if (!fn) missing_releaser(kind);
        fn(raw, aux);                                  /* march_tls_ctx_free */
        break;
    case MARCH_HANDLE_PROCESS:
        march_process_release_handle(raw);           /* closes, SIGTERMs, reaps */
        break;
    case MARCH_HANDLE_QUIC_ENDPOINT:
    case MARCH_HANDLE_QUIC_CONN:
    case MARCH_HANDLE_QUIC_SEND:
    case MARCH_HANDLE_QUIC_RECV:
        if (!fn) missing_releaser(kind);
        fn(raw, aux);                                  /* march_quic.c */
        break;
    case MARCH_HANDLE_TCP_BORROWED:
    default:
        break;                         /* the HTTP event loop owns the fd */
    }
}

static void handle_release(void *h) {
    int64_t kind = h_kind(h), raw = h_raw(h), aux = h_auxv(h);
    fd_own(owned_fd(kind, raw, aux), 0);
    void (*hook)(int64_t, int64_t, int64_t) = march_handle_test_release_hook;
    if (hook) { hook(kind, raw, aux); return; }
    release_kind(kind, raw, aux);
}

void *march_handle_new(int64_t kind, int64_t raw, int64_t aux) {
    void *h = march_alloc(MARCH_HANDLE_SIZE);
    ((march_hdr *)h)->tag = MARCH_HANDLE_TAG;
    ((march_hdr *)h)->pad = (int32_t)kind;
    *(int64_t *)((char *)h + 16) = raw;
    *(int64_t *)((char *)h + 24) = aux;
    atomic_init(h_state(h), 0);
    MARCH_HANDLE_SPARE(h) = NULL;
    fd_own(owned_fd(kind, raw, aux), 1);
    return h;
}

/* ── The entered stack ────────────────────────────────────────────────────
 *
 * A use is handle_enter ... handle_leave in March code, and a panic between
 * the two never leaves: the in-flight count stays up, so a close sets CLOSED
 * and then waits for a leave that cannot come (a Listener keeps its port
 * bound until the box is dropped).  So each green thread keeps the boxes it
 * has entered and not left (march_auth_state.entered, beside the saved
 * authorities), each with a reference so the box outlives the entry.  The
 * panic catchers take the depth with their authority mark and unwind to it
 * (march_cap_mark / march_cap_unwind); a green thread that dies inside a use
 * (killed while parked in recv, the commoner case) has its entries left by
 * the scheduler's reap.
 *
 * Uses nest (Tls over a Socket), so leave removes the newest entry for its
 * box, which is the top one unless March code left out of order.  A leave
 * that finds no entry (a C caller on a thread that did not enter) only
 * counts.  close and close_drain take a count of their own without an
 * entry: they are C code that cannot panic.
 *
 * Without a scheduler in the link (a unit test) the state is per OS thread. */
static _Thread_local march_auth_state no_sched_state;
static inline march_auth_state *entered_state(void) {
    return march_sched_auth_state ? march_sched_auth_state() : &no_sched_state;
}

static void entered_push(void *h) {
    march_auth_state *st = entered_state();
    if (__builtin_expect(st->elen == st->ecap, 0)) {
        uint32_t cap = st->ecap ? st->ecap * 2 : 8;
        void **v = (void **)realloc(st->entered, (size_t)cap * sizeof(void *));
        if (!v) { fprintf(stderr, "march: out of memory (entered handles)\n"); abort(); }
        st->entered = v;
        st->ecap = cap;
    }
    march_incrc(h);
    st->entered[st->elen++] = h;
}

/* Removes the newest entry for [h]; 0 when this thread has none. */
static int entered_pop(void *h) {
    march_auth_state *st = entered_state();
    for (uint32_t i = st->elen; i > 0; i--) {
        if (st->entered[i - 1] != h) continue;
        for (uint32_t j = i; j < st->elen; j++) st->entered[j - 1] = st->entered[j];
        st->elen--;
        return 1;
    }
    return 0;
}

int64_t march_handle_enter(void *h, int64_t kind) {
    check_box(h, "enter");
    int32_t k = h_kind(h);
    if (__builtin_expect(k != kind && !(kind == MARCH_HANDLE_TCP && k == MARCH_HANDLE_TCP_BORROWED), 0))
        handle_fatal("enter", h, kind);
    _Atomic int64_t *st = h_state(h);
    int64_t s = atomic_load_explicit(st, memory_order_acquire);
    for (;;) {
        if (s & ST_CLOSED) return -1;
        if (atomic_compare_exchange_weak_explicit(st, &s, s + IN_ONE,
                                                  memory_order_acq_rel, memory_order_acquire)) {
            entered_push(h);
            return h_raw(h);
        }
    }
}

/* One use fewer; releases when it was the last one of a closed box. */
static void handle_leave_count(void *h) {
    _Atomic int64_t *st = h_state(h);
    int64_t s = atomic_load_explicit(st, memory_order_acquire);
    for (;;) {
        if (__builtin_expect((s & IN_MASK) == 0, 0)) {
            fprintf(stderr, "march: handle leave without a matching enter\n");
            march_abort("march: handle leave without a matching enter");
        }
        int64_t ns = s - IN_ONE;
        int release = (ns & IN_MASK) == 0 && (ns & ST_CLOSED) && !(ns & ST_RELEASED);
        if (release) ns |= ST_RELEASED;
        if (atomic_compare_exchange_weak_explicit(st, &s, ns,
                                                  memory_order_acq_rel, memory_order_acquire)) {
            if (release) handle_release(h);
            return;
        }
    }
}

void march_handle_leave(void *h) {
    check_box(h, "leave");
    int mine = entered_pop(h);
    handle_leave_count(h);
    if (mine) march_decrc(h);          /* the entered stack's reference */
}

/* A use its thread will never leave: the one a caught panic jumped out of
 * (march_handle_unwind_to), or one a dead green thread was inside (the
 * scheduler's reap).  [h] is an entry taken off an entered stack. */
void march_handle_leave_abandoned(void *h) {
    handle_leave_count(h);
    march_decrc(h);
}

uint32_t march_handle_depth(void) {
    return entered_state()->elen;
}

void march_handle_unwind_to(uint32_t depth) {
    march_auth_state *st = entered_state();
    while (st->elen > depth) march_handle_leave_abandoned(st->entered[--st->elen]);
}

int64_t march_handle_close(void *h) {
    check_box(h, "close");
    _Atomic int64_t *st = h_state(h);
    int64_t s = atomic_load_explicit(st, memory_order_acquire);
    for (;;) {
        if (s & ST_CLOSED) return 0;
        /* Set CLOSED and take an in-flight reference of our own in one step,
         * so the descriptor stays ours through the shutdown below. */
        if (atomic_compare_exchange_weak_explicit(st, &s, (s | ST_CLOSED) + IN_ONE,
                                                  memory_order_acq_rel, memory_order_acquire))
            break;
    }
    /* [s] is the state just before our CAS: its in-flight count is exactly
     * the uses that can still be parked (no new one can enter now). */
    int others = (s & IN_MASK) != 0;
    int32_t k = h_kind(h);
    if (k == MARCH_HANDLE_TCP || k == MARCH_HANDLE_LISTENER || k == MARCH_HANDLE_UDP) {
        (void)shutdown((int)h_raw(h), SHUT_RDWR);     /* wake a parked recv/accept (Linux) */
        fd_cancel_waits(h_raw(h));                     /* ... and everywhere else */
    } else if (k == MARCH_HANDLE_TLS && others) {
        (void)shutdown((int)h_auxv(h), SHUT_RD);      /* a reader parked in SSL_read */
        fd_cancel_waits(h_auxv(h));
    } else if (others && k >= 1 && k <= MARCH_HANDLE_MAX_KIND) {
        void (*cancel)(int64_t, int64_t) = atomic_load_explicit(&g_cancellers[k], memory_order_acquire);
        if (cancel) cancel(h_raw(h), h_auxv(h));
    }
    handle_leave_count(h);                             /* releases if nothing else is in flight */
    return 1;
}

/* Set CLOSED like march_handle_close, but do nothing to the descriptor and
 * return holding an in-flight use of the caller's own (1), or 0 when the box
 * was closed already.  The use keeps a borrowed descriptor open (a drain
 * waits for it) until march_handle_close_release.  WebSocket.abort. */
int64_t march_handle_close_hold(void *h) {
    check_box(h, "close_hold");
    _Atomic int64_t *st = h_state(h);
    int64_t s = atomic_load_explicit(st, memory_order_acquire);
    for (;;) {
        if (s & ST_CLOSED) return 0;
        if (atomic_compare_exchange_weak_explicit(st, &s, (s | ST_CLOSED) + IN_ONE,
                                                  memory_order_acq_rel, memory_order_acquire))
            return 1;
    }
}

/* End the use march_handle_close_hold returned (1); releases the box if it
 * was the last one in flight. */
void march_handle_close_release(void *h) {
    check_box(h, "close_release");
    handle_leave_count(h);
}

/* Cancel every fd wait on [fd] (march_sched_fdwait_cancel), so a use parked
 * on it wakes now.  Sticky until forgotten: a borrowed box's drain forgets
 * it (march_handle_close_drain), accept forgets it on a reused number. */
void march_handle_cancel_fd_waits(int64_t fd) {
    fd_cancel_waits(fd);
}

static int64_t drain_now_ms(void) {
    if (march_now_ms) return march_now_ms();
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Wait about a millisecond without holding a scheduler thread: park a green
 * thread (the use we wait for may be another green thread on this scheduler
 * thread), sleep an OS thread (the HTTP event loop, a WebSocket thread). */
static void drain_pause(void) {
    if (march_sched_current && march_sched_current() && march_sched_park_self_until) {
        (void)march_sched_park_self_until(drain_now_ms() + 1);
        return;
    }
    struct timespec ts = { 0, 1000000 };
    (void)nanosleep(&ts, NULL);
}

/* Final review I1 (ocap phase 2b): a borrowed box (an HTTP Conn's socket, a
 * plain ws:// socket) used to be closed with march_handle_close, whose
 * release is a no-op for TCP_BORROWED, and the server then closed the fd at
 * once.  A use already in flight (a task parked in Socket.recv on a Conn it
 * kept) went on with the descriptor NUMBER after that close, so the next
 * accept could hand the number to another client and the stale use read that
 * client's bytes.  Here the close waits for the in-flight uses to leave
 * first, waking them as close does. */
int64_t march_handle_close_drain(void *h, int64_t timeout_ms) {
    check_box(h, "close_drain");
    _Atomic int64_t *st = h_state(h);
    int64_t s = atomic_load_explicit(st, memory_order_acquire);
    int own = 0;
    for (;;) {
        if (s & ST_CLOSED) break;                  /* closed already: still drain */
        if (atomic_compare_exchange_weak_explicit(st, &s, (s | ST_CLOSED) + IN_ONE,
                                                  memory_order_acq_rel, memory_order_acquire)) {
            own = 1;
            break;
        }
    }
    int64_t mine = own ? IN_ONE : 0;
    int32_t k = h_kind(h);
    /* A borrowed ws:// value carries a session generation above bit 32. */
    int64_t fd = (k == MARCH_HANDLE_TLS) ? h_auxv(h)
               : (k == MARCH_HANDLE_TCP_BORROWED) ? (int64_t)(uint32_t)h_raw(h)
               : h_raw(h);
    int woke = 0;
    if ((s & IN_MASK) != 0 && fd >= 0 &&
        (k == MARCH_HANDLE_TCP || k == MARCH_HANDLE_TCP_BORROWED ||
         k == MARCH_HANDLE_LISTENER || k == MARCH_HANDLE_UDP)) {
        (void)shutdown((int)fd, SHUT_RDWR);       /* wake a parked recv (Linux) */
        fd_cancel_waits(fd);                       /* ... and everywhere else */
        woke = 1;
    }
    int64_t deadline = drain_now_ms() + (timeout_ms > 0 ? timeout_ms : 0);
    int drained = 1;
    for (;;) {
        int64_t cur = atomic_load_explicit(st, memory_order_acquire);
        if ((cur & IN_MASK) <= mine) break;
        if (drain_now_ms() >= deadline) { drained = 0; break; }
        drain_pause();
    }
    /* The sticky cancel would otherwise outlive the borrowed descriptor (a
     * TCP_BORROWED release never forgets it) and cancel the waits of the
     * next connection that gets the number.  Owned kinds forget it at
     * release, which must still see it if a use is stranded.  Forget it
     * even when this drain did not cancel: march_handle_cancel_fd_waits
     * (WebSocket.abort) may have, and with nothing in flight there is no
     * use left for it to protect. */
    if (drained && k == MARCH_HANDLE_TCP_BORROWED && fd >= 0) fd_forget_cancel(fd);
    if (own) handle_leave_count(h);                /* releases (owned kinds) */
    return drained;
}

/* A descriptor number just came back from accept().  A drain that timed out
 * on a borrowed box (a use still in flight after the wait) keeps the sticky
 * fd-wait cancel on purpose, to protect that use, and the server then
 * closed the descriptor.  The cancel is keyed by the number, so once accept
 * hands the number to a new connection, every wait on that connection would
 * fail with ECANCELED until its own drain forgot it: one connection broke a
 * later, unrelated one.  The new descriptor has no use to protect yet, so
 * the cancel goes. */
void march_handle_fd_accepted(int64_t fd) {
    fd_forget_cancel(fd);
}

/* The owner of a borrowed descriptor is about to close() it, after a drain
 * that may have timed out (keeping the sticky cancel).  Forget the cancel
 * first: once closed, the number can come back from socket() as well as
 * from accept() (a Depot reconnect, an outbound HTTP client), and that new
 * descriptor would get ECANCELED on every wait.  A use still stranded past
 * the drain loses the cancel's protection on the reused number; the drain's
 * shutdown and its wake already ended every wait that use had parked. */
void march_handle_fd_closing(int64_t fd) {
    fd_forget_cancel(fd);
}

/* Hand the descriptor over (to a TLS box, or to code that keeps raw fds):
 * close the box without releasing.  Refused (-1, nothing changes) when the
 * box is closed; when it is a TCP_BORROWED box, whose descriptor is not the
 * box's to give away; and while another use is in flight -- an in-flight
 * count above the caller's own one (the caller may be inside a use, as
 * Tls.connect is, or not) -- because that use would go on with a descriptor
 * its new owner may close. */
int64_t march_handle_detach(void *h) {
    check_box(h, "detach");
    if (h_kind(h) == MARCH_HANDLE_TCP_BORROWED) return -1;
    _Atomic int64_t *st = h_state(h);
    int64_t s = atomic_load_explicit(st, memory_order_acquire);
    for (;;) {
        if (s & ST_CLOSED) return -1;
        if ((s & IN_MASK) > IN_ONE) return -1;
        if (atomic_compare_exchange_weak_explicit(st, &s, s | ST_CLOSED | ST_RELEASED,
                                                  memory_order_acq_rel, memory_order_acquire)) {
            fd_own(owned_fd(h_kind(h), h_raw(h), h_auxv(h)), 0);
            return h_raw(h);
        }
    }
}

int64_t march_handle_is_closed(void *h) {
    check_box(h, "is_closed");
    return (atomic_load_explicit(h_state(h), memory_order_acquire) & ST_CLOSED) ? 1 : 0;
}

int64_t march_handle_aux(void *h) {
    check_box(h, "aux");
    return h_auxv(h);
}

int64_t march_handle_kind(void *h) {
    check_box(h, "kind");
    return h_kind(h);
}

/* The last reference is gone, so no other thread can touch the box.  A box
 * with a stranded in-flight count (a panic between enter and leave) is still
 * released: nobody is left to use the descriptor. */
void march_handle_dtor(void *h) {
    /* The spare's owner (march_http.c) keeps a reference there; drop it
     * whether or not the descriptor was released already. */
    void *spare = MARCH_HANDLE_SPARE(h);
    if (spare && h_kind(h) == MARCH_HANDLE_TCP_BORROWED) {
        MARCH_HANDLE_SPARE(h) = NULL;
        void (*spare_free)(void *) = atomic_load_explicit(&g_spare_free, memory_order_acquire);
        if (spare_free) spare_free(spare);
    }
    _Atomic int64_t *st = h_state(h);
    int64_t s = atomic_load_explicit(st, memory_order_acquire);
    for (;;) {
        if (s & ST_RELEASED) return;
        if (atomic_compare_exchange_weak_explicit(st, &s, s | ST_CLOSED | ST_RELEASED,
                                                  memory_order_acq_rel, memory_order_acquire))
            break;
    }
    handle_release(h);
}
