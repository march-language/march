/* Idle dozing (see "Dozing" and "Preemption-daemon doze" in
 * march_scheduler.c): an idle process stops waking ~1,000 times a second per
 * thread, and still
 *   1. wakes a timed park on time, after the schedulers have dozed off;
 *   2. honours a shorter timer registered while everything dozes;
 *   3. lets dozing schedulers steal work a running proc spawns locally;
 *   4. exits promptly once the last proc is done.
 * Compiled standalone with march_scheduler.c, 4 schedulers and a 60 s doze. */
#define _DEFAULT_SOURCE
#define _DARWIN_C_SOURCE
#include "march_scheduler.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <mach/mach.h>
#endif

/* Context switches of the whole process: getrusage's ru_nvcsw is always 0
 * on macOS, so read the task's own count there. */
static long nvcsw(void) {
#if defined(__APPLE__)
    task_events_info_data_t ev;
    mach_msg_type_number_t n = TASK_EVENTS_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_EVENTS_INFO, (task_info_t)&ev, &n) != KERN_SUCCESS)
        return -1;
    return (long)ev.csw;
#else
    struct rusage ru;
    getrusage(RUSAGE_SELF, &ru);
    return ru.ru_nvcsw;
#endif
}

static void park_until(int64_t deadline) {
    while (march_now_ms() < deadline)
        (void)march_sched_park_self_until(deadline);
}

/* 1: a long park, measured for lateness and for wakeups while it lasts. */
static _Atomic int64_t g_late_ms = -1;
static _Atomic long    g_switches = -1;
static void long_park(void *arg) {
    (void)arg;
    park_until(march_now_ms() + 200);         /* let everything doze off */
    long before = nvcsw();
    int64_t deadline = march_now_ms() + 1000;
    park_until(deadline);
    atomic_store(&g_late_ms, march_now_ms() - deadline);
    atomic_store(&g_switches, nvcsw() - before);
}

/* 2: a foreign thread spawns a proc with a short park while everything
 * dozes behind a long one. */
static _Atomic int64_t g_short_late_ms = -1;
static void short_park(void *arg) {
    (void)arg;
    int64_t deadline = march_now_ms() + 20;
    park_until(deadline);
    atomic_store(&g_short_late_ms, march_now_ms() - deadline);
}
static void holder(void *arg) {
    (void)arg;
    park_until(march_now_ms() + 1500);
}
static void *foreign_spawner(void *arg) {
    (void)arg;
    struct timespec ts = { 0, 400 * 1000000L };   /* well into a doze */
    nanosleep(&ts, NULL);
    march_sched_spawn(short_park, NULL);
    return NULL;
}

/* 3: after a doze, a proc spawns spinning children onto its own deque, which
 * signals nobody: only a scheduler that woke to steal can run one elsewhere.
 * The children spin until one of them has run on a second thread, so the case
 * waits for the steal instead of betting that it fits in a fixed window (a
 * loaded machine lost that bet,
 * specs/progress/2026-12-19-flake-scheduler-idle-spinners-distinct.md).  It
 * cannot pass without a steal: the test is built with a doze that outlasts
 * SPIN_LIMIT_MS (SCHED_DOZE_MAX_NS in test/dune), so a scheduler nobody wakes
 * stays asleep and every child keeps to the spawner's thread. */
#define SPINNERS 4
#define SPIN_LIMIT_MS 15000
static _Atomic int       g_spin_n = 0;        /* children that ran */
static _Atomic uintptr_t g_spin_first = 0;    /* the first thread one ran on */
static _Atomic int       g_spin_stolen = 0;   /* one ran on another thread */
static _Atomic int64_t   g_spin_t0 = 0;
static _Atomic int64_t   g_steal_ms = -1;     /* the spawns to the steal */

/* Never inlined, and opaque to the optimiser: glibc declares pthread_self
 * const, but a proc's thread changes across a yield. */
static uintptr_t __attribute__((noinline)) current_thread(void) {
    __asm__ volatile("" ::: "memory");
    return (uintptr_t)pthread_self();
}
static void spinner(void *arg) {
    (void)arg;
    atomic_fetch_add(&g_spin_n, 1);
    int64_t t0 = atomic_load(&g_spin_t0);
    volatile uint64_t x = 0;
    while (!atomic_load(&g_spin_stolen) && march_now_ms() < t0 + SPIN_LIMIT_MS) {
        uintptr_t none = 0, self = current_thread();
        if (!atomic_compare_exchange_strong(&g_spin_first, &none, self) && none != self) {
            atomic_store(&g_steal_ms, march_now_ms() - t0);
            atomic_store(&g_spin_stolen, 1);
        }
        for (int i = 0; i < 10000; i++) x += (uint64_t)i;
        march_yield_from_compiled();
    }
}
static void spawner(void *arg) {
    (void)arg;
    park_until(march_now_ms() + 300);
    atomic_store(&g_spin_t0, march_now_ms());
    for (int i = 0; i < SPINNERS; i++) march_sched_spawn(spinner, NULL);
}

/* 4: the last proc's exit time, against march_sched_run's return. */
static _Atomic int64_t g_done_ms = 0;
static void quick(void *arg) {
    (void)arg;
    park_until(march_now_ms() + 400);
    atomic_store(&g_done_ms, march_now_ms());
}

int main(void) {
    alarm(60);
    setvbuf(stdout, NULL, _IOLBF, 0);   /* keep the measurements if an assert aborts */

    /* 1 */
    march_sched_init();
    march_sched_spawn(long_park, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    printf("  long park: %lld ms late, %ld context switches in 1 s idle\n",
           (long long)atomic_load(&g_late_ms), atomic_load(&g_switches));
    assert(atomic_load(&g_late_ms) >= 0 && atomic_load(&g_late_ms) < 100);
    /* Five threads ticking every 1 ms made ~5,000; dozing makes a few dozen. */
    assert(atomic_load(&g_switches) >= 0 && atomic_load(&g_switches) < 1000);

    /* 2 */
    march_sched_init();
    march_sched_spawn(holder, NULL);
    pthread_t t;
    assert(pthread_create(&t, NULL, foreign_spawner, NULL) == 0);
    march_sched_request_shutdown();
    march_sched_run();
    pthread_join(t, NULL);
    printf("  short park under a doze: %lld ms late\n",
           (long long)atomic_load(&g_short_late_ms));
    assert(atomic_load(&g_short_late_ms) >= 0 && atomic_load(&g_short_late_ms) < 100);

    /* 3 */
    march_sched_init();
    march_sched_spawn(spawner, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    printf("  %d of %d spinners ran; first steal after %lld ms\n",
           atomic_load(&g_spin_n), SPINNERS, (long long)atomic_load(&g_steal_ms));
    assert(atomic_load(&g_spin_n) == SPINNERS);
    assert(atomic_load(&g_spin_stolen) && "no dozing scheduler woke to steal");

    /* 4 */
    march_sched_init();
    march_sched_spawn(quick, NULL);
    march_sched_request_shutdown();
    march_sched_run();
    int64_t lag = march_now_ms() - atomic_load(&g_done_ms);
    printf("  run returned %lld ms after the last proc\n", (long long)lag);
    assert(lag >= 0 && lag < 100);

    printf("test_scheduler_idle: all passed\n");
    return 0;
}
