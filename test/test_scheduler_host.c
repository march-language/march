/* Loop hosts (march_sched_host_*): green threads run by an OS thread that is
 * not a scheduler, the way the HTTP event loop runs its handlers.  Compiled
 * standalone with march_scheduler.c and march_reclaim.c at two scheduler
 * threads.  The schedulers run on a background thread (march_sched_run, with
 * the preemption daemon and the fdwait poller); this test's own main thread
 * plays the event loop: it hosts the procs and waits for their wakes on a
 * pipe, exactly like march_http_evloop.c waits on its kqueue/epoll.
 *
 * What must hold:
 *   1. a proc that never parks finishes inside march_sched_host_spawn, on the
 *      host's thread;
 *   2. a proc parked on a socket leaves the host free (another hosted proc
 *      runs meanwhile), is woken onto the host by a write from a scheduler
 *      green thread, with a notify, and resumes on the host's thread;
 *   3. a timed park (sleep) resumes on the host the same way;
 *   4. a proc spawned FROM a hosted proc is an ordinary proc and runs on a
 *      scheduler (it used to be pushed on the host's unused deque);
 *   5. a hosted proc that yields goes back on the host's queue, and
 *      march_sched_host_run says so;
 *   6. the next hosted procs reuse a dead one's stack and context, also
 *      after it grew (and a stack grown past the cache's limit is not kept);
 *   7. release mode: a proc leaves the host the first time it parks;
 *   8. what a host keeps of its dead procs for its next ones (their place in
 *      the live counts, their code-epoch pins, its chunk of pids) is not
 *      visible from outside, is given back when the epoch advances or the
 *      host closes, and does not grow the pid registry;
 * and it prints what a hosted spawn-run-reap costs. */
#include "march_scheduler.h"
#include "march_reclaim.h"
#include <assert.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static march_sched_host *g_host;

/* The code-epoch table, normally march_dispatch.c's (march_scheduler.c only
 * has weak stand-ins), counting pins so case 8 can check them. */
static _Atomic uint32_t g_epoch_now = 1;
static _Atomic int64_t  g_epoch_pin[3];
uint32_t march_epoch_current(void) { return atomic_load(&g_epoch_now); }
int  march_epoch_pin(uint32_t e)   { atomic_fetch_add(&g_epoch_pin[e], 1); return 0; }
void march_epoch_unpin(uint32_t e) { assert(atomic_fetch_sub(&g_epoch_pin[e], 1) > 0); }
static pthread_t g_host_thread;
static int g_wake[2];                 /* notify writes a byte here */
static _Atomic int g_notifies = 0;
static _Atomic int g_test_done = 0;

/* Which thread runs us, read afresh.  glibc declares pthread_self()
 * __attribute__((const)), so two calls in one function may be folded into
 * one even when the proc moved to another thread in between (a park). */
static pthread_t (*volatile g_self_fn)(void) = pthread_self;
__attribute__((noinline)) static int on_host(void) {
    return pthread_equal(g_self_fn(), g_host_thread);
}

static void notify(void *arg) {
    (void)arg;
    atomic_fetch_add(&g_notifies, 1);
    char c = 'w';
    (void)!write(g_wake[1], &c, 1);
}

/* The "event loop": wait for a wake (or poll when procs are runnable), run
 * the host, until [done] is set or [ms] elapses. */
static void loop_until(_Atomic int *done, int64_t ms) {
    int64_t until = march_now_ms() + ms;
    int more = 0;
    while (!atomic_load(done) && march_now_ms() < until) {
        march_reclaim_quiescent();
        struct pollfd p = { g_wake[0], POLLIN, 0 };
        if (!more) march_reclaim_offline();
        int n = poll(&p, 1, more ? 0 : 50);
        if (!more) march_reclaim_online();
        if (n > 0) { char buf[64]; (void)!read(g_wake[0], buf, sizeof buf); }
        more = march_sched_host_run(g_host);
    }
}

/* Off any green thread.  Not usleep: march_scheduler.h's _XOPEN_SOURCE
 * hides it on glibc. */
static void os_sleep_ms(long ms) {
    struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L };
    while (nanosleep(&ts, &ts) != 0) {}
}

static void nap(int64_t ms) {
    int64_t until = march_now_ms() + ms;
    while (march_now_ms() < until) march_sched_park_self_until(until);
}

/* ── 1. never parks ── */
static _Atomic int g_quick_done = 0;
static _Atomic int g_quick_on_host = 0;
static void quick(void *arg) {
    (void)arg;
    atomic_store(&g_quick_on_host, on_host());
    atomic_store(&g_quick_done, 1);
}

/* ── 2. parks on a socket ── */
static int g_sv[2];
static _Atomic int g_sock_result = -99;
static _Atomic int g_sock_before_on_host = 0, g_sock_after_on_host = 0;
static _Atomic int g_sock_done = 0;
static void sock_waiter(void *arg) {
    (void)arg;
    atomic_store(&g_sock_before_on_host, on_host());
    int r = march_sched_wait_fd(g_sv[0], 0, march_now_ms() + 5000);
    atomic_store(&g_sock_result, r);
    atomic_store(&g_sock_after_on_host, on_host());
    atomic_store(&g_sock_done, 1);
}
static _Atomic int g_writers_done = 0;   /* late_writer is through with g_sv */
static void late_writer(void *arg) {   /* an ordinary proc, on a scheduler */
    (void)arg;
    nap(60);
    char c = 'x';
    (void)!write(g_sv[1], &c, 1);
    atomic_fetch_add(&g_writers_done, 1);
}
static void close_sv(int writers) {
    while (atomic_load(&g_writers_done) < writers) os_sleep_ms(1);
    close(g_sv[0]); close(g_sv[1]);
}

/* ── 3. sleeps ── */
static _Atomic int g_sleep_done = 0;
static _Atomic int64_t g_slept = -1;
static void sleeper(void *arg) {
    (void)arg;
    int64_t t0 = march_now_ms();
    march_sleep_ms(50);
    atomic_store(&g_slept, march_now_ms() - t0);
    atomic_store(&g_sleep_done, on_host() ? 1 : -1);
}

/* ── 4. spawns an ordinary proc ── */
static _Atomic int g_child_ran = 0;      /* 1 on a scheduler, -1 on the host */
static void child(void *arg) {
    (void)arg;
    atomic_store(&g_child_ran, on_host() ? -1 : 1);
}
static void spawner(void *arg) {
    (void)arg;
    assert(march_sched_spawn(child, NULL) != NULL);
}

/* ── 5. yields ── */
static _Atomic int g_yield_done = 0;
static void yielder(void *arg) {
    (void)arg;
    for (int i = 0; i < 3; i++) march_sched_yield();
    atomic_store(&g_yield_done, 1);
}

/* ── 6. deep stacks ── */
static _Atomic int g_deep_ok = 0;
__attribute__((noinline)) static int deep(int n) {
    volatile char buf[1024];
    buf[0] = (char)n;
    buf[sizeof buf - 1] = 1;
    return n ? deep(n - 1) + buf[sizeof buf - 1] : 0;
}
static void deep_proc(void *arg) {
    int n = (int)(long)arg;
    if (deep(n) == n) atomic_fetch_add(&g_deep_ok, 1);
}

/* ── 7. release mode: a proc leaves the host at its first switch-out ── */
static _Atomic int g_rel_done = 0;       /* 1 finished on a scheduler, -1 on the host */
static _Atomic int g_rel_started_on_host = 0;
static void rel_waiter(void *arg) {
    (void)arg;
    atomic_store(&g_rel_started_on_host, on_host());
    int r = march_sched_wait_fd(g_sv[0], 0, march_now_ms() + 5000);
    assert(r == MARCH_FDWAIT_READY);
    atomic_store(&g_rel_done, on_host() ? -1 : 1);
}
static _Atomic int g_rel_yield_done = 0;
static void rel_yielder(void *arg) {
    (void)arg;
    march_sched_yield();
    atomic_store(&g_rel_yield_done, on_host() ? -1 : 1);
}

static void empty(void *arg) { (void)arg; }

/* The scheduler side: `main` stays alive until the test is over. */
static void sched_main(void *arg) {
    (void)arg;
    while (!atomic_load(&g_test_done)) nap(20);
}
static void *sched_thread(void *arg) {
    (void)arg;
    march_sched_spawn(sched_main, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    return NULL;
}

int main(void) {
    alarm(60);
    assert(pipe(g_wake) == 0);
    fcntl(g_wake[0], F_SETFL, O_NONBLOCK);
    fcntl(g_wake[1], F_SETFL, O_NONBLOCK);
    g_host_thread = pthread_self();

    march_sched_init();
    pthread_t st;
    assert(pthread_create(&st, NULL, sched_thread, NULL) == 0);
    /* Until the preemption daemon runs, a proc that waits for a socket blocks
     * its thread instead of parking.  Wait for the daemon itself, not for a
     * fixed time: a loaded machine may start the thread late.  The signal can
     * be set (here: to what it is) only before the daemon starts; alarm()
     * bounds the loop. */
    while (march_sched_set_preempt_signal(march_preempt_signal()) == 0) os_sleep_ms(1);

    march_reclaim_sched_attach();
    g_host = march_sched_host_new(notify, NULL);
    assert(g_host);

    /* 1 */
    assert(march_sched_host_spawn(g_host, quick, NULL) == 0);
    assert(atomic_load(&g_quick_done) == 1);       /* finished in place */
    assert(atomic_load(&g_quick_on_host) == 1);
    assert(march_sched_host_live(g_host) == 0);

    /* 2 */
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, g_sv) == 0);
    assert(march_sched_host_spawn(g_host, sock_waiter, NULL) == 0);
    assert(atomic_load(&g_sock_done) == 0);        /* parked */
    assert(march_sched_host_live(g_host) == 1);
    atomic_store(&g_quick_done, 0);
    assert(march_sched_host_spawn(g_host, quick, NULL) == 0);
    assert(atomic_load(&g_quick_done) == 1);       /* the host was free */
    int notifies0 = atomic_load(&g_notifies);
    assert(march_sched_spawn(late_writer, NULL) != NULL);
    loop_until(&g_sock_done, 5000);
    assert(atomic_load(&g_sock_done) == 1);
    assert(atomic_load(&g_sock_result) == MARCH_FDWAIT_READY);
    assert(atomic_load(&g_sock_before_on_host) == 1);
    assert(atomic_load(&g_sock_after_on_host) == 1);
    assert(atomic_load(&g_notifies) > notifies0);  /* woken from another thread */
    assert(march_sched_host_live(g_host) == 0);
    close_sv(1);

    /* 3 */
    assert(march_sched_host_spawn(g_host, sleeper, NULL) == 0);
    assert(atomic_load(&g_sleep_done) == 0);
    loop_until(&g_sleep_done, 5000);
    assert(atomic_load(&g_sleep_done) == 1);
    assert(atomic_load(&g_slept) >= 50 && atomic_load(&g_slept) < 2000);
    assert(march_sched_host_live(g_host) == 0);

    /* 4 */
    assert(march_sched_host_spawn(g_host, spawner, NULL) == 0);
    assert(march_sched_host_live(g_host) == 0);
    for (int i = 0; i < 500 && atomic_load(&g_child_ran) == 0; i++) os_sleep_ms(10);
    assert(atomic_load(&g_child_ran) == 1);

    /* 5 */
    assert(march_sched_host_spawn(g_host, yielder, NULL) == 0);
    assert(atomic_load(&g_yield_done) == 0);
    assert(march_sched_host_live(g_host) == 1);
    assert(march_sched_host_run(g_host) == 1);     /* yielded again: still queued */
    loop_until(&g_yield_done, 5000);
    assert(atomic_load(&g_yield_done) == 1);
    assert(march_sched_host_live(g_host) == 0);

    /* 6: ~40 KiB (cached, grown), ~100 KiB (too deep to keep), shallow */
    {
        long depths[] = { 40, 40, 100, 1, 40, 100, 100, 1, 1, 40 };
        int nd = (int)(sizeof depths / sizeof depths[0]);
        for (int i = 0; i < nd; i++)
            assert(march_sched_host_spawn(g_host, deep_proc, (void *)depths[i]) == 0);
        assert(atomic_load(&g_deep_ok) == nd);
        assert(march_sched_host_live(g_host) == 0);
    }

    /* 7 */
    march_sched_host_set_release(g_host, 1);
    atomic_store(&g_quick_done, 0);
    assert(march_sched_host_spawn(g_host, quick, NULL) == 0);
    assert(atomic_load(&g_quick_done) == 1);       /* still finishes in place */
    assert(atomic_load(&g_quick_on_host) == 1);
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, g_sv) == 0);
    assert(march_sched_host_spawn(g_host, rel_waiter, NULL) == 0);
    assert(atomic_load(&g_rel_started_on_host) == 1);
    assert(march_sched_host_live(g_host) == 0);    /* released at the park */
    assert(march_sched_spawn(late_writer, NULL) != NULL);
    for (int i = 0; i < 500 && atomic_load(&g_rel_done) == 0; i++) os_sleep_ms(10);
    assert(atomic_load(&g_rel_done) == 1);         /* finished on a scheduler */
    close_sv(2);
    assert(march_sched_host_spawn(g_host, rel_yielder, NULL) == 0);
    assert(march_sched_host_live(g_host) == 0);
    for (int i = 0; i < 500 && atomic_load(&g_rel_yield_done) == 0; i++) os_sleep_ms(10);
    assert(atomic_load(&g_rel_yield_done) == 1);
    march_sched_host_set_release(g_host, 0);

    /* Cost of one hosted spawn + run + reap of a proc that does nothing. */
    {
        const int n = 20000;
        struct timespec a, b;
        clock_gettime(CLOCK_MONOTONIC, &a);
        for (int i = 0; i < n; i++) {
            assert(march_sched_host_spawn(g_host, empty, NULL) == 0);
            if ((i & 255) == 0) march_reclaim_quiescent();
        }
        clock_gettime(CLOCK_MONOTONIC, &b);
        double ns = ((b.tv_sec - a.tv_sec) * 1e9 + (b.tv_nsec - a.tv_nsec)) / n;
        printf("  hosted spawn+run+reap: %.0f ns per proc\n", ns);
        assert(march_sched_host_live(g_host) == 0);
    }

    /* 8.  Only sched_main is alive once the released procs are reaped. */
    for (int i = 0; i < 500 && march_sched_stat(0) != 1; i++) os_sleep_ms(10);
    assert(march_sched_stat(0) == 1);
    int64_t spawned = march_sched_total_spawned();
    int64_t reg = march_sched_registry_bytes();
    for (int i = 0; i < 5000; i++) {
        assert(march_sched_host_spawn(g_host, empty, NULL) == 0);
        if ((i & 255) == 0) march_reclaim_quiescent();
    }
    assert(march_sched_total_spawned() == spawned + 5000);
    assert(march_sched_stat(0) == 1);
    assert(march_sched_registry_bytes() <= reg + 8192);  /* not one chunk per 512 */
    int64_t main_pin = 1;                          /* sched_main's, on epoch 1 */
    assert(atomic_load(&g_epoch_pin[1]) > main_pin);   /* the host keeps some */
    atomic_store(&g_epoch_now, 2);                 /* march_epoch_advance */
    march_sched_hosts_drop_pins();
    assert(atomic_load(&g_epoch_pin[1]) == main_pin);
    assert(march_sched_host_spawn(g_host, empty, NULL) == 0);
    assert(atomic_load(&g_epoch_pin[1]) == main_pin);
    assert(atomic_load(&g_epoch_pin[2]) == 1);

    march_sched_host_close(g_host);
    assert(atomic_load(&g_epoch_pin[2]) == 0);
    assert(march_sched_stat(0) == 1);
    march_reclaim_sched_detach();
    atomic_store(&g_test_done, 1);
    pthread_join(st, NULL);
    printf("test_scheduler_host: all passed\n");
    return 0;
}
