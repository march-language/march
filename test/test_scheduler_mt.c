/* test_scheduler_mt.c — Phase 3 multi-threaded scheduler tests.
 *
 * These tests run with the default MARCH_NUM_SCHEDULERS=4 (multi-threaded)
 * to exercise work-stealing and cross-scheduler message passing.
 *
 * Tests
 * ─────
 *  Phase 3 (multi-threaded)
 *  1. test_multithread_spawn_10000 — Spawn 10,000 processes across multiple
 *                                    schedulers, each increments an atomic
 *                                    counter. Verify all complete.
 *  2. test_multithread_send_recv   — 50 sender processes send 10 messages each
 *                                    to one receiver; verify all 500 arrive.
 *  3. test_work_stealing           — Spawn 200 busy processes; all should
 *                                    complete even when distributed across
 *                                    schedulers via work-stealing.
 */

#ifndef _XOPEN_SOURCE
#  define _XOPEN_SOURCE 700
#endif
#include "../runtime/march_scheduler.h"
#include <stdio.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <stdint.h>
#include <unistd.h>

/* ── Lightweight test harness ─────────────────────────────────────────── */

static int g_tests_passed = 0;
static int g_tests_failed = 0;

#define TEST_ASSERT(cond, msg) do {                                          \
    if (!(cond)) {                                                           \
        fprintf(stderr, "  FAIL [%s:%d]: %s\n", __func__, __LINE__, (msg)); \
        g_tests_failed++;                                                    \
        return;                                                              \
    }                                                                        \
} while (0)

#define TEST_PASS() do {                    \
    printf("  PASS: %s\n", __func__);       \
    g_tests_passed++;                       \
} while (0)

/* Request shutdown before running so the scheduler stops once the finite,
 * self-terminating batch of work drains, rather than idle-nanosleeping forever
 * waiting for a main green thread that a C harness never has. See the fuller
 * note in test_scheduler.c. */
static void run_to_quiescence(void) {
    march_sched_request_shutdown();
    march_sched_run();
}

/* ── Test 1: test_multithread_spawn_10000 ─────────────────────────────── */
/*
 * Spawn 10,000 processes across multiple schedulers, each increments an
 * atomic counter. Verify all complete.
 */

static _Atomic int g_mt_counter = 0;

static void mt_worker(void *arg) {
    (void)arg;
    atomic_fetch_add_explicit(&g_mt_counter, 1, memory_order_relaxed);
}

static void test_multithread_spawn_10000(void) {
    g_mt_counter = 0;
    march_sched_init();
    for (int i = 0; i < 10000; i++) {
        march_proc *p = march_sched_spawn(mt_worker, NULL);
        TEST_ASSERT(p != NULL, "spawn should succeed");
    }
    run_to_quiescence();
    TEST_ASSERT(g_mt_counter == 10000, "all 10000 processes should complete");
    TEST_PASS();
}

/* ── Test 2: test_multithread_send_recv ───────────────────────────────── */
/*
 * Multiple sender processes send to one receiver across threads.
 * 50 senders × 10 messages each = 500 total messages.
 */

static _Atomic int g_mt_recv_count = 0;
static _Atomic int g_mt_senders_done = 0;
static march_proc *g_mt_receiver = NULL;

static void mt_recv_loop(void *arg) {
    int expected = (int)(intptr_t)arg;
    for (int i = 0; i < expected; i++) {
        void *msg = march_sched_recv();
        if (msg) atomic_fetch_add_explicit(&g_mt_recv_count, 1, memory_order_relaxed);
    }
    /* Wait for all senders to finish before exiting. Without this, a sender
     * running on another scheduler thread could call march_sched_send() on
     * g_mt_receiver after the scheduler has already freed it (use-after-free). */
    while (atomic_load_explicit(&g_mt_senders_done, memory_order_acquire) < 50) {
        march_sched_yield();
    }
}

static void mt_sender(void *arg) {
    (void)arg;
    for (int i = 0; i < 10; i++) {
        march_sched_send(g_mt_receiver, (void *)(intptr_t)(i + 1));
        march_sched_yield();
    }
    atomic_fetch_add_explicit(&g_mt_senders_done, 1, memory_order_release);
}

static void test_multithread_send_recv(void) {
    g_mt_recv_count = 0;
    g_mt_senders_done = 0;
    march_sched_init();
    g_mt_receiver = march_sched_spawn(mt_recv_loop, (void *)(intptr_t)500);
    for (int i = 0; i < 50; i++) {
        march_sched_spawn(mt_sender, NULL);
    }
    run_to_quiescence();
    TEST_ASSERT(g_mt_recv_count == 500, "receiver should get all 500 messages");
    TEST_PASS();
}

/* ── Test 3: test_work_stealing ───────────────────────────────────────── */
/*
 * Spawn 200 processes that do busy work (ticking reductions). All should
 * complete even though they're distributed across schedulers via stealing.
 */

static _Atomic int g_steal_counter = 0;

static void steal_worker(void *arg) {
    (void)arg;
    for (int i = 0; i < 1000; i++) {
        march_sched_tick();
    }
    atomic_fetch_add_explicit(&g_steal_counter, 1, memory_order_relaxed);
}

static void test_work_stealing(void) {
    g_steal_counter = 0;
    march_sched_init();
    for (int i = 0; i < 200; i++) {
        march_sched_spawn(steal_worker, NULL);
    }
    run_to_quiescence();
    TEST_ASSERT(g_steal_counter == 200, "all 200 processes should complete via stealing");
    TEST_PASS();
}

/* ── Test 4: test_runnext_spinning_waker ──────────────────────────────── */
/*
 * A wake made by a green thread goes to its own scheduler's run-next slot
 * (march_sched_wake -> runnext_put), to run once the waker switches out.  A
 * waker that never switches out must not strand its target there: an idle
 * scheduler takes it from the slot.  Here the sender spins, without yielding,
 * until the receiver has run; before idle schedulers looked in other
 * schedulers' slots this would spin to the 2 s deadline.
 */

static _Atomic int     g_rn_parking  = 0;
static _Atomic int     g_rn_got      = 0;
static _Atomic int64_t g_rn_latency  = -1;
static march_proc     *g_rn_receiver = NULL;

static void rn_receiver(void *arg) {
    (void)arg;
    atomic_store(&g_rn_parking, 1);
    (void)march_sched_recv();
    atomic_store(&g_rn_got, 1);
}

static void rn_spinning_sender(void *arg) {
    (void)arg;
    while (!atomic_load(&g_rn_parking)) march_sched_yield();
    usleep(20 * 1000);   /* let the receiver finish parking */
    int64_t t0 = march_now_ms();
    march_sched_send(g_rn_receiver, (void *)(intptr_t)1);
    while (!atomic_load(&g_rn_got) && march_now_ms() - t0 < 2000) { /* spin */ }
    atomic_store(&g_rn_latency, march_now_ms() - t0);
}

static void test_runnext_spinning_waker(void) {
    g_rn_parking = 0;
    g_rn_got     = 0;
    g_rn_latency = -1;
    march_sched_init();
    g_rn_receiver = march_sched_spawn(rn_receiver, NULL);
    march_sched_spawn(rn_spinning_sender, NULL);
    run_to_quiescence();
    TEST_ASSERT(g_rn_got == 1, "receiver should get the message");
    TEST_ASSERT(g_rn_latency >= 0 && g_rn_latency < 500,
                "an idle scheduler should run the target while its waker spins");
    TEST_PASS();
}

/* ── Entry point ──────────────────────────────────────────────────────── */

int main(void) {
    printf("=== March Green Thread Scheduler — Phase 3 Multi-Thread Tests ===\n");
    test_multithread_spawn_10000();
    test_multithread_send_recv();
    test_work_stealing();
    test_runnext_spinning_waker();
    printf("\nResults: %d passed, %d failed\n",
           g_tests_passed, g_tests_failed);
    return g_tests_failed > 0 ? 1 : 0;
}
