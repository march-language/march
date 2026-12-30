/* march_sched_wait_fd: park a green thread on a socket instead of blocking
 * its scheduler thread.  Compiled standalone with march_scheduler.c only,
 * at ONE scheduler thread (-DMARCH_NUM_SCHEDULERS=1): every case here has
 * two green threads where one waits on a socket the other has yet to write,
 * so with a single OS thread the only way the writer ever runs is if the
 * waiter really parked.  A wait that blocked the thread would hang the case,
 * and alarm(30) turns that hang into a failure.
 * specs/progress/2026-09-16-park-socket-waits.md. */
#include "march_scheduler.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <netdb.h>
#include <stdlib.h>
#include <errno.h>
#include <time.h>

static int g_sv[2];
static _Atomic int     g_result   = -99;
static _Atomic int64_t g_waited   = -1;
static _Atomic int     g_second   = -99;

/* A parking delay: park_self_until, never usleep (which would hold the one
 * scheduler thread and prove nothing). */
static void nap(int64_t ms) {
    int64_t until = march_now_ms() + ms;
    while (march_now_ms() < until) march_sched_park_self_until(until);
}

/* 1. Woken by a write that happens AFTER the wait began. */
static void waiter_woken(void *arg) {
    (void)arg;
    int64_t start = march_now_ms();
    int r = march_sched_wait_fd(g_sv[0], 0, march_now_ms() + 5000);
    atomic_store(&g_result, r);
    atomic_store(&g_waited, march_now_ms() - start);
}
static void late_writer(void *arg) {
    (void)arg;
    nap(60);
    char c = 'x';
    (void)write(g_sv[1], &c, 1);
}

/* 2. A silent peer: the deadline fires, and only the deadline. */
static void waiter_times_out(void *arg) {
    (void)arg;
    int64_t start = march_now_ms();
    int r = march_sched_wait_fd(g_sv[0], 0, march_now_ms() + 120);
    atomic_store(&g_result, r);
    atomic_store(&g_waited, march_now_ms() - start);
}

/* 3. Data already there before the wait: ready at once, no parking needed. */
static void waiter_ready_already(void *arg) {
    (void)arg;
    int64_t start = march_now_ms();
    int r = march_sched_wait_fd(g_sv[0], 0, march_now_ms() + 5000);
    atomic_store(&g_result, r);
    atomic_store(&g_waited, march_now_ms() - start);
}

/* 5. shutdown(2) on the fd another green thread is parked on wakes it:
 * what tcp_shutdown relies on to end a survivor's readers (a close() would
 * silently drop the poller registration and never wake anyone). */
static void late_shutdown(void *arg) {
    (void)arg;
    nap(60);
    (void)shutdown(g_sv[0], SHUT_RDWR);
}

/* 6. march_sched_wait_fds: two fds, the SECOND becomes readable. */
static int g_sv2[2];
static _Atomic int g_which = -99;
static void waiter_any(void *arg) {
    (void)arg;
    int fds[2] = { g_sv[0], g_sv2[0] };
    atomic_store(&g_which, march_sched_wait_fds(fds, 2, march_now_ms() + 5000));
}
static void late_writer_second(void *arg) {
    (void)arg;
    nap(60);
    char c = 'z';
    (void)write(g_sv2[1], &c, 1);
}

/* 7. march_sched_getaddrinfo parks: with the helper delayed 150 ms (test
 * hook), a sibling green thread that naps 30 ms finishes FIRST -- on one
 * scheduler thread that is only possible if the resolver parked. */
static _Atomic int64_t g_resolve_done_at = 0, g_sibling_done_at = 0;
static _Atomic int     g_resolve_rc = -99;
static void resolver(void *arg) {
    (void)arg;
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_INET; hints.ai_socktype = SOCK_STREAM; hints.ai_flags = AI_NUMERICHOST;
    int rc = march_sched_getaddrinfo("127.0.0.1", "80", &hints, &res);
    atomic_store(&g_resolve_rc, rc == 0 && res ? 0 : (rc ? rc : -1));
    if (res) freeaddrinfo(res);
    atomic_store(&g_resolve_done_at, march_now_ms());
}
static void sibling(void *arg) {
    (void)arg;
    nap(30);
    atomic_store(&g_sibling_done_at, march_now_ms());
}

/* 4. Two waiters on one fd are both woken by one write. */
static void second_waiter(void *arg) {
    (void)arg;
    int r = march_sched_wait_fd(g_sv[0], 0, march_now_ms() + 5000);
    atomic_store(&g_second, r);
}

/* 9. A parked proc gives back the stack it no longer uses: it recurses
 * ~256 KiB deep, returns, parks on a socket (stack_trim_idle), and is
 * woken; its committed stack is then small again, and a second deep
 * recursion still works (the stack grows back through the fault handler). */
static _Atomic long g_trim_deep = -1, g_trim_parked = -1, g_trim_again = -1;
static _Atomic int  g_trim_rc = -99;
static long committed_now(void) {
    march_proc *p = march_sched_current();
    return (long)((char *)p->stack_mmap_base + p->stack_alloc - (char *)p->stack_base);
}
/* Called through a volatile pointer, every byte of its frame written:
 * nothing the optimizer can flatten into a loop or shrink. */
static int recurse(int n);
static int (*volatile recurse_p)(int) = recurse;
__attribute__((noinline)) static int recurse(int n) {
    volatile char pad[1024];
    for (int i = 0; i < (int)sizeof pad; i++) pad[i] = (char)n;
    if (n == 0) return pad[0];
    return recurse_p(n - 1) + pad[1023];
}
static void deep_then_park(void *arg) {
    (void)arg;
    (void)recurse_p(256);
    atomic_store(&g_trim_deep, committed_now());
    atomic_store(&g_trim_rc, march_sched_wait_fd(g_sv[0], 0, march_now_ms() + 5000));
    atomic_store(&g_trim_parked, committed_now());
    (void)recurse_p(256);
    atomic_store(&g_trim_again, committed_now());
}

static void drain(int fd) {
    char buf[16];
    int fl = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    while (recv(fd, buf, sizeof buf, 0) > 0) {}
    fcntl(fd, F_SETFL, fl);
}

static void fresh_pair(void) {
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, g_sv) == 0);
}

/* 9. A reader and a writer parked on the SAME socket, in both orders: a
 * WebSocket handler waiting for a frame while another green thread waits
 * for room to send.  epoll keeps one event set per fd, so arming only the
 * newest waiter's direction (EPOLL_CTL_MOD) dropped the other one's
 * interest, and a one-shot event for one direction disarmed the other: the
 * second waiter then slept to its deadline.  kqueue has separate filters. */
static _Atomic int     g_rw_rd = -99, g_rw_wr = -99;
static _Atomic int64_t g_rw_rd_at = -1, g_rw_wr_at = -1;
static int64_t         g_rw_t0;
static void rw_reader(void *arg) {
    (void)arg;
    int r = march_sched_wait_fd(g_sv[0], 0, march_now_ms() + 5000);
    atomic_store(&g_rw_rd_at, march_now_ms() - g_rw_t0);
    atomic_store(&g_rw_rd, r);
}
static void rw_writer(void *arg) {
    (void)arg;
    int r = march_sched_wait_fd(g_sv[0], 1, march_now_ms() + 5000);
    atomic_store(&g_rw_wr_at, march_now_ms() - g_rw_t0);
    atomic_store(&g_rw_wr, r);
}
static void rw_make_readable(void) { char c = 'r'; (void)write(g_sv[1], &c, 1); }
static void rw_make_writable(void) { drain(g_sv[1]); }
/* One direction becomes ready at ~60 ms, the other only at ~1500 ms, so a
 * waiter whose interest was dropped shows: it would sleep until the other
 * waiter's event (whose removal re-armed the fd) instead of waking at 60. */
#define RW_LATE_MS 1500
static void rw_writable_then_readable(void *arg) {
    (void)arg; nap(60); rw_make_writable(); nap(RW_LATE_MS - 60); rw_make_readable();
}
static void rw_readable_then_writable(void *arg) {
    (void)arg; nap(60); rw_make_readable(); nap(RW_LATE_MS - 60); rw_make_writable();
}
/* g_sv[0] with a full send buffer (not writable) and nothing to read. */
static void rw_fresh_full(void) {
    fresh_pair();
    int fl = fcntl(g_sv[0], F_GETFL, 0);
    fcntl(g_sv[0], F_SETFL, fl | O_NONBLOCK);
    char buf[4096];
    memset(buf, 'f', sizeof buf);
    while (send(g_sv[0], buf, sizeof buf, 0) > 0) {}
    atomic_store(&g_rw_rd, -99); atomic_store(&g_rw_wr, -99);
    atomic_store(&g_rw_rd_at, -1); atomic_store(&g_rw_wr_at, -1);
}
static void rw_case(void (*first)(void *), void (*second)(void *), void (*events)(void *),
                    int reader_early) {
    rw_fresh_full();
    march_sched_init();
    g_rw_t0 = march_now_ms();
    march_sched_spawn(first, NULL);       /* parks first */
    march_sched_spawn(second, NULL);      /* parks second: re-arms the fd */
    march_sched_spawn(events, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    if (getenv("FDWAIT_TEST_VERBOSE"))
        printf("  rw case: reader %d at %lld ms, writer %d at %lld ms\n",
               atomic_load(&g_rw_rd), (long long)atomic_load(&g_rw_rd_at),
               atomic_load(&g_rw_wr), (long long)atomic_load(&g_rw_wr_at));
    assert(atomic_load(&g_rw_rd) == MARCH_FDWAIT_READY);
    assert(atomic_load(&g_rw_wr) == MARCH_FDWAIT_READY);
    /* The early direction's waiter woke for its own event (~60 ms), the
     * late one for its event (~1500 ms), neither for the 5 s deadline. */
    int64_t early = reader_early ? atomic_load(&g_rw_rd_at) : atomic_load(&g_rw_wr_at);
    int64_t late  = reader_early ? atomic_load(&g_rw_wr_at) : atomic_load(&g_rw_rd_at);
    assert(early < RW_LATE_MS / 2);
    assert(late >= RW_LATE_MS - 100 && late < RW_LATE_MS + 1500);
    drain(g_sv[0]); close(g_sv[0]); close(g_sv[1]);
}

/* 8. Wake latency: ping-pong over a socketpair between two green threads.
 * Every hop parks the reader until the other side writes.  When only the
 * preempt daemon drained the poller (once per MARCH_QUANTUM_US, 1 ms) each
 * hop waited for the next tick, so a typical round trip took two ticks or
 * more; a scheduler that polls for I/O wakes the reader as soon as the byte
 * lands.
 *
 * Judged on the MEDIAN round trip, not on their sum: a loaded machine makes
 * some of them slow (a shared macOS runner took 150 ms for all 200, over the
 * old limit of 100), but waiting for a tick slows most of them.  With both
 * I/O pollers turned off the median is about 2200 us, against about 10.  Not
 * a lower percentile: some hops land just before a tick, and the fastest
 * tenth is about 100 us even then. */
#define PP_ROUNDS 200
#define PP_MEDIAN_MAX_US 1500   /* under the two ticks of a tick-bound trip */
static int g_pp[2];
static int64_t g_pp_us[PP_ROUNDS];   /* written by pinger, read after the run */
static _Atomic int     g_pp_ok      = 0;
static int64_t pp_now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}
static int pp_cmp(const void *a, const void *b) {
    int64_t x = *(const int64_t *)a, y = *(const int64_t *)b;
    return (x > y) - (x < y);
}
static void pp_hop(int fd, char *c) {
    int r = march_sched_wait_fd(fd, 0, march_now_ms() + 5000);
    if (r != MARCH_FDWAIT_READY || read(fd, c, 1) != 1) atomic_store(&g_pp_ok, -1);
}
static void pinger(void *arg) {
    (void)arg;
    char c = 'p';
    for (int i = 0; i < PP_ROUNDS; i++) {
        int64_t start = pp_now_us();
        if (write(g_pp[0], &c, 1) != 1) atomic_store(&g_pp_ok, -1);
        pp_hop(g_pp[0], &c);
        g_pp_us[i] = pp_now_us() - start;
    }
    if (atomic_load(&g_pp_ok) == 0) atomic_store(&g_pp_ok, 1);
}
static void ponger(void *arg) {
    (void)arg;
    char c;
    for (int i = 0; i < PP_ROUNDS; i++) {
        pp_hop(g_pp[1], &c);
        if (write(g_pp[1], &c, 1) != 1) atomic_store(&g_pp_ok, -1);
    }
}

/* 10. march_sched_fdwait_cancel / _forget (final review I1): cancel is
 * sticky until forgotten, wakes a parked waiter with ECANCELED, and is O(1)
 * per fd (a per-fd flag table, not a scanned list). */
static _Atomic int g_cx_rc    = -99;
static _Atomic int g_cx_errno = 0;
static void cancel_waiter(void *arg) {
    (void)arg;
    int r = march_sched_wait_fd(g_sv[0], 0, march_now_ms() + 5000);
    atomic_store(&g_cx_errno, r == MARCH_FDWAIT_ERROR ? march_errno_now() : 0);
    atomic_store(&g_cx_rc, r);
}
static void late_canceller(void *arg) {
    (void)arg;
    nap(60);
    march_sched_fdwait_cancel(g_sv[0]);
}

int main(void) {
    alarm(30);

    /* 1 */
    fresh_pair();
    march_sched_init();
    march_sched_spawn(waiter_woken, NULL);
    march_sched_spawn(late_writer, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    assert(atomic_load(&g_result) == MARCH_FDWAIT_READY);
    {
        int64_t w = atomic_load(&g_waited);
        assert(w >= 40 && w < 2000);    /* woke for the write, not the deadline */
    }
    drain(g_sv[0]); close(g_sv[0]); close(g_sv[1]);

    /* 2 */
    fresh_pair();
    march_sched_init();
    march_sched_spawn(waiter_times_out, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    assert(atomic_load(&g_result) == MARCH_FDWAIT_TIMEOUT);
    {
        int64_t w = atomic_load(&g_waited);
        assert(w >= 100 && w < 2000);
    }
    close(g_sv[0]); close(g_sv[1]);

    /* 3 */
    fresh_pair();
    { char c = 'y'; (void)write(g_sv[1], &c, 1); }
    march_sched_init();
    march_sched_spawn(waiter_ready_already, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    assert(atomic_load(&g_result) == MARCH_FDWAIT_READY);
    assert(atomic_load(&g_waited) < 1000);
    drain(g_sv[0]); close(g_sv[0]); close(g_sv[1]);

    /* 4 */
    fresh_pair();
    atomic_store(&g_result, -99);
    atomic_store(&g_second, -99);
    march_sched_init();
    march_sched_spawn(waiter_woken, NULL);
    march_sched_spawn(second_waiter, NULL);
    march_sched_spawn(late_writer, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    assert(atomic_load(&g_result) == MARCH_FDWAIT_READY);
    assert(atomic_load(&g_second) == MARCH_FDWAIT_READY);
    drain(g_sv[0]); close(g_sv[0]); close(g_sv[1]);

    /* 5 */
    fresh_pair();
    atomic_store(&g_result, -99);
    march_sched_init();
    march_sched_spawn(waiter_woken, NULL);
    march_sched_spawn(late_shutdown, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    assert(atomic_load(&g_result) == MARCH_FDWAIT_READY);
    {
        int64_t w = atomic_load(&g_waited);
        assert(w >= 40 && w < 2000);    /* woke for the shutdown, not the deadline */
    }
    close(g_sv[0]); close(g_sv[1]);

    /* 6 */
    fresh_pair();
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, g_sv2) == 0);
    march_sched_init();
    march_sched_spawn(waiter_any, NULL);
    march_sched_spawn(late_writer_second, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    assert(atomic_load(&g_which) == 2);    /* index 1, reported as index + 1 */
    drain(g_sv2[0]); close(g_sv[0]); close(g_sv[1]); close(g_sv2[0]); close(g_sv2[1]);

    /* 7 */
    setenv("MARCH_TEST_RESOLVE_DELAY_MS", "150", 1);
    march_sched_init();
    march_sched_spawn(resolver, NULL);
    march_sched_spawn(sibling, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    unsetenv("MARCH_TEST_RESOLVE_DELAY_MS");
    assert(atomic_load(&g_resolve_rc) == 0);
    assert(atomic_load(&g_sibling_done_at) > 0);
    assert(atomic_load(&g_sibling_done_at) < atomic_load(&g_resolve_done_at));   /* the resolver parked */

    /* 9: writer parks first, reader second (the reader's arm must keep the
     * writer's interest); the writer's event fires first (the one-shot must
     * not leave the reader disarmed).  Then the mirror image. */
    rw_case(rw_writer, rw_reader, rw_writable_then_readable, 0);
    rw_case(rw_reader, rw_writer, rw_readable_then_writable, 1);
    rw_case(rw_writer, rw_reader, rw_readable_then_writable, 1);
    rw_case(rw_reader, rw_writer, rw_writable_then_readable, 0);

    /* 9 */
    fresh_pair();
    march_sched_init();
    march_sched_spawn(deep_then_park, NULL);
    march_sched_spawn(late_writer, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    assert(atomic_load(&g_trim_rc) == MARCH_FDWAIT_READY);
    {
        long page = sysconf(_SC_PAGESIZE);
        long deep = atomic_load(&g_trim_deep), parked = atomic_load(&g_trim_parked),
             again = atomic_load(&g_trim_again);
        printf("  stack trim: %ld KiB deep, %ld KiB after parking, %ld KiB deep again\n",
               deep / 1024, parked / 1024, again / 1024);
        assert(deep >= 256 * 1024);
        assert(parked <= 2 * page + 8192);   /* the frames in use, nothing below */
        assert(again >= 256 * 1024);
    }
    drain(g_sv[0]); close(g_sv[0]); close(g_sv[1]);

    printf("test_scheduler_fdwait: all passed\n");
    /* 8 */
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, g_pp) == 0);
    march_sched_init();
    march_sched_spawn(ponger, NULL);
    march_sched_spawn(pinger, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    assert(atomic_load(&g_pp_ok) == 1);
    qsort(g_pp_us, PP_ROUNDS, sizeof g_pp_us[0], pp_cmp);
    printf("  ping-pong: %d round trips, median %lld us, slowest %lld us\n",
           PP_ROUNDS, (long long)g_pp_us[PP_ROUNDS / 2], (long long)g_pp_us[PP_ROUNDS - 1]);
    fflush(stdout);
    assert(g_pp_us[PP_ROUNDS / 2] < PP_MEDIAN_MAX_US);
    close(g_pp[0]); close(g_pp[1]);

    /* 10 */
    fresh_pair();
    /* Off the scheduler (the blocking path): set, test, forget. */
    march_sched_fdwait_cancel(g_sv[0]);
    march_sched_fdwait_cancel(g_sv[0]);              /* idempotent */
    errno = 0;
    assert(march_sched_wait_fd(g_sv[0], 0, march_now_ms() + 50) == MARCH_FDWAIT_ERROR);
    assert(errno == ECANCELED);
    assert(march_sched_wait_fd(g_sv[1], 0, march_now_ms() + 20) == MARCH_FDWAIT_TIMEOUT);
    march_sched_fdwait_forget(g_sv[0]);
    assert(march_sched_wait_fd(g_sv[0], 0, march_now_ms() + 20) == MARCH_FDWAIT_TIMEOUT);
    march_sched_fdwait_forget(g_sv[0]);              /* forgetting twice is harmless */
    /* A descriptor number far above the first chunk. */
    march_sched_fdwait_cancel(300000);
    errno = 0;
    assert(march_sched_wait_fd(300000, 0, march_now_ms() + 50) == MARCH_FDWAIT_ERROR);
    assert(errno == ECANCELED);
    march_sched_fdwait_forget(300000);
    /* A parked green waiter is woken by a cancel, with ECANCELED. */
    march_sched_init();
    march_sched_spawn(cancel_waiter, NULL);
    march_sched_spawn(late_canceller, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    assert(atomic_load(&g_cx_rc) == MARCH_FDWAIT_ERROR);
    assert(atomic_load(&g_cx_errno) == ECANCELED);
    march_sched_fdwait_forget(g_sv[0]);
    assert(march_sched_wait_fd(g_sv[0], 0, march_now_ms() + 20) == MARCH_FDWAIT_TIMEOUT);
    close(g_sv[0]); close(g_sv[1]);
    /* 50k cancels then 50k forgets (one broadcast's evictions).  The old
     * scanned list took ~730 ms here on an Apple M-series laptop; the flag
     * table takes ~1 ms.  The bound sits well over 100x the table's cost so
     * a slow shared runner cannot flake it, and still under the list's. */
    {
        enum { NCX = 50000, BASE = 100000 };
        int64_t t0 = march_now_ms();
        for (int i = 0; i < NCX; i++) march_sched_fdwait_cancel(BASE + i);
        for (int i = 0; i < NCX; i++) march_sched_fdwait_forget(BASE + i);
        int64_t dt = march_now_ms() - t0;
        printf("  fd-wait cancel: %d cancels + forgets in %lld ms\n", NCX, (long long)dt);
        assert(dt < 250);
        /* All forgotten: a wait on one of the numbers is not cancelled. */
        errno = 0;
        int r = march_sched_wait_fd(BASE + 7, 0, march_now_ms() + 20);
        assert(!(r == MARCH_FDWAIT_ERROR && errno == ECANCELED));
    }

    return 0;
}
