/* test_dispatch.c — HCR versioned dispatch table (runtime/march_dispatch.c).
 *
 * Tests
 * ─────
 *  1. first publish becomes current; enter pins it and returns its fn_ptr
 *  2. leave drops the refcount back to zero
 *  3. a second publish advances current; enter sees the new version
 *  4. a caller pinned to the old version stays pinned across a publish, and
 *     leave targets that old version (not current)
 *  5. publish fails (-1) when no non-current ring slot is reclaimable, and
 *     succeeds again once the blocking caller leaves
 *  6. impl_hash is stored per version and retrievable
 *  7. out-of-range name_id is handled safely
 *  8. reclaim never dlcloses a version a reader can still pin (deterministic:
 *     a reader runs INSIDE the close hook, i.e. while "dlclose" is in flight)
 *  9. the same property under real threads: readers pin the version about to
 *     be reclaimed while a publisher cycles; no pin may overlap its close
 * 10. the per-slot reclaim condition (II.4.2): a unit pinned to epoch 5 that
 *     calls a function last changed at epoch 2 keeps the epoch-2 version
 *     alive although epoch 2 itself has no pins
 * 11. equal epochs (epoch-less publishes): enter_gen prefers current
 * 12. a staged version is invisible to every reader until it is committed
 * 13. the epoch pin table: pin/unpin/reserve/advance and a full table
 * 14. runtime slot registration: ensure_capacity / reserve_slot /
 *     publish_name grow the table past its base slots in chunks; a reserved
 *     slot is inert until published; growth is safe under concurrent readers
 * 15. a born slot's first version (ring epoch 0) serves every older epoch,
 *     is kept while one is pinned, and is displayed at its born epoch
 */
#include "../runtime/march_dispatch.h"
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <pthread.h>
#include <sched.h>
#include <unistd.h>
#include <time.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <signal.h>
#include <fcntl.h>
#include <sys/wait.h>

static int g_failed = 0;

#define CHECK(cond, msg) do {                                               \
    if (!(cond)) {                                                          \
        fprintf(stderr, "  FAIL [%s:%d]: %s\n", __func__, __LINE__, (msg)); \
        g_failed++;                                                         \
    }                                                                       \
} while (0)

/* distinct fake code pointers — never called, just compared */
static void *FN1 = (void *)0x1111;
static void *FN2 = (void *)0x2222;
static void *FN3 = (void *)0x3333;

static const char *H1 = "1111111111111111111111111111111111111111111111111111111111111111";
static const char *H2 = "2222222222222222222222222222222222222222222222222222222222222222";
static const char *S1 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
static const char *S2 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

static void test_first_publish_and_enter(void) {
    march_dispatch_init(4);
    int idx = march_dispatch_publish(0, FN1, H1, NULL, MARCH_NATIVE);
    CHECK(idx == 0, "first publish uses ring index 0");
    CHECK(march_dispatch_current(0) == 0, "current is 0 after first publish");

    uint32_t v = 99;
    void *fn = march_dispatch_enter(0, &v);
    CHECK(fn == FN1, "enter returns the published fn_ptr");
    CHECK(v == 0, "enter reports the pinned version index");
    CHECK(march_dispatch_refs(0, 0) == 1, "refs incremented to 1 after enter");
    march_dispatch_leave(0, v);
    march_dispatch_shutdown();
}

static void test_leave_drops_refs(void) {
    march_dispatch_init(4);
    march_dispatch_publish(0, FN1, H1, NULL, MARCH_NATIVE);
    uint32_t v;
    march_dispatch_enter(0, &v);
    march_dispatch_leave(0, v);
    CHECK(march_dispatch_refs(0, 0) == 0, "refs back to 0 after leave");
    march_dispatch_shutdown();
}

static void test_second_publish_advances_current(void) {
    march_dispatch_init(4);
    march_dispatch_publish(0, FN1, H1, NULL, MARCH_NATIVE);
    int idx2 = march_dispatch_publish(0, FN2, H2, NULL, MARCH_NATIVE);
    CHECK(idx2 == 1, "second publish uses the other ring slot");
    CHECK(march_dispatch_current(0) == 1, "current advanced to 1");
    uint32_t v;
    void *fn = march_dispatch_enter(0, &v);
    CHECK(fn == FN2, "enter now returns the new version");
    CHECK(v == 1, "pinned version is the new one");
    march_dispatch_leave(0, v);
    march_dispatch_shutdown();
}

static void test_old_version_stays_pinned(void) {
    march_dispatch_init(4);
    march_dispatch_publish(0, FN1, H1, NULL, MARCH_NATIVE);
    uint32_t vold;
    void *fnold = march_dispatch_enter(0, &vold);   /* pin v0 */
    CHECK(fnold == FN1, "old caller entered v0");

    march_dispatch_publish(0, FN2, H2, NULL, MARCH_NATIVE); /* current -> 1 */
    uint32_t vnew;
    void *fnnew = march_dispatch_enter(0, &vnew);    /* pin v1 */
    CHECK(fnnew == FN2, "new caller entered v1");
    CHECK(vnew == 1, "new caller pinned v1");
    CHECK(march_dispatch_refs(0, 0) == 1, "old version still pinned (refs 1)");
    CHECK(march_dispatch_refs(0, 1) == 1, "new version pinned (refs 1)");

    march_dispatch_leave(0, vold);                   /* unpin the OLD version */
    CHECK(march_dispatch_refs(0, 0) == 0, "old version unpinned");
    CHECK(march_dispatch_refs(0, 1) == 1, "new version untouched by old leave");
    march_dispatch_leave(0, vnew);
    march_dispatch_shutdown();
}

static void *FN4 = (void *)0x4444;

static void test_publish_blocked_then_unblocked(void) {
    march_dispatch_init(4);
    march_dispatch_publish(0, FN1, H1, NULL, MARCH_NATIVE); /* v0, current 0 */
    uint32_t v0, v1;
    march_dispatch_enter(0, &v0);                     /* pin v0 */
    march_dispatch_publish(0, FN2, H2, NULL, MARCH_NATIVE); /* v1, current 1 */
    march_dispatch_enter(0, &v1);                     /* pin v1 */
    CHECK(march_dispatch_publish(0, FN3, H1, NULL, MARCH_NATIVE) == 2,
          "third publish takes the free third ring slot");

    /* Cap is 3 (D32); every ring slot is occupied: slot 2 is current, slots 0
       and 1 have calls in flight.  A fourth publish has no reclaimable slot. */
    CHECK(!march_dispatch_can_stage(0), "can_stage reports no slot");
    int idx4 = march_dispatch_publish(0, FN4, H1, NULL, MARCH_NATIVE);
    CHECK(idx4 == -1, "publish blocked while old versions are pinned");
    CHECK(march_dispatch_current(0) == 2, "current unchanged after blocked publish");

    march_dispatch_leave(0, v0);                      /* free slot 0 */
    CHECK(march_dispatch_can_stage(0), "can_stage sees the freed slot");
    int idx4b = march_dispatch_publish(0, FN4, H1, NULL, MARCH_NATIVE);
    CHECK(idx4b == 0, "publish reclaims the freed slot");
    CHECK(march_dispatch_current(0) == 0, "current advanced to reclaimed slot");
    march_dispatch_leave(0, v1);
    march_dispatch_shutdown();
}

static void test_impl_hash_stored(void) {
    march_dispatch_init(4);
    march_dispatch_publish(2, FN1, H1, NULL, MARCH_NATIVE);
    CHECK(strcmp(march_dispatch_impl_hash(2, 0), H1) == 0, "impl_hash stored per version");
    march_dispatch_shutdown();
}

static void test_out_of_range_is_safe(void) {
    march_dispatch_init(2);
    CHECK(march_dispatch_publish(5, FN1, H1, NULL, MARCH_NATIVE) == -1, "publish out of range -> -1");
    uint32_t v;
    CHECK(march_dispatch_enter(5, &v) == NULL, "enter out of range -> NULL");
    march_dispatch_leave(5, 0); /* must not crash */
    march_dispatch_shutdown();
}

static void test_name_registry(void) {
    march_dispatch_init(4);
    march_dispatch_register_name(0, "App.foo");
    march_dispatch_register_name(1, "App.bar");
    march_dispatch_register_name(2, "App.baz");

    uint32_t id = 99;
    CHECK(march_dispatch_name_to_id("App.foo", &id) == 1 && id == 0, "lookup App.foo -> 0");
    CHECK(march_dispatch_name_to_id("App.bar", &id) == 1 && id == 1, "lookup App.bar -> 1");
    CHECK(march_dispatch_name_to_id("App.baz", &id) == 1 && id == 2, "lookup App.baz -> 2");
    CHECK(march_dispatch_name_to_id("App.missing", &id) == 0, "lookup unknown -> 0");
    march_dispatch_shutdown();
    /* After shutdown, registry is cleared. */
    CHECK(march_dispatch_name_to_id("App.foo", &id) == 0, "after shutdown, registry cleared");
    march_dispatch_init(0);   /* leave in clean state for subsequent tests */
    march_dispatch_shutdown();
    printf("PASS: test_name_registry\n");
}

/* ── Concurrency regression: startup-window publish/enter race ──────────────
 *
 * Reproduces the HCR startup crash: HTTP worker threads call
 * march_dispatch_enter on boundary slots while the main thread is still running
 * the initial publish loop (the "serve a request during warmup" window).
 *
 * Before the live-gate fix, enter() could observe a calloc-zeroed slot
 * (current=0, ring[0].fn_ptr=NULL) or a half-written slot and return a NULL /
 * torn fn_ptr, which the generated call site jumps to (crash / OOM from a
 * corrupted value).  The fix makes enter() return a slot's fn_ptr ONLY after
 * acquire-observing the release store of `live`, so the ONLY outcomes are:
 *   (a) a fully-published pointer we actually published, or
 *   (b) NULL, meaning "not published yet" (the call site falls back to a direct
 *       static call — safe).
 * A non-NULL pointer that was never published would be a torn read: must be 0.
 */
#define RACE_SLOTS   32
#define RACE_WORKERS 6

static void *g_race_expected[RACE_SLOTS];
static _Atomic int  g_race_go   = 0;
static _Atomic int  g_race_stop = 0;
static _Atomic long g_race_bad  = 0;   /* non-NULL, never-published => torn read */
static _Atomic long g_race_ok   = 0;
static _Atomic long g_race_null = 0;

static int race_is_expected(void *p) {
    for (int i = 0; i < RACE_SLOTS; i++)
        if (g_race_expected[i] == p) return 1;
    return 0;
}

static void *race_worker(void *arg) {
    (void)arg;
    while (!atomic_load_explicit(&g_race_go, memory_order_acquire)) { }
    while (!atomic_load_explicit(&g_race_stop, memory_order_acquire)) {
        for (uint32_t id = 0; id < RACE_SLOTS; id++) {
            uint32_t v = 0;
            void *fn = march_dispatch_enter(id, &v);
            if (fn == NULL) {
                atomic_fetch_add_explicit(&g_race_null, 1, memory_order_relaxed);
            } else if (!race_is_expected(fn)) {
                atomic_fetch_add_explicit(&g_race_bad, 1, memory_order_relaxed);
            } else {
                atomic_fetch_add_explicit(&g_race_ok, 1, memory_order_relaxed);
                march_dispatch_leave(id, v);
            }
        }
    }
    return NULL;
}

static void test_startup_publish_enter_race(void) {
    for (int i = 0; i < RACE_SLOTS; i++)
        g_race_expected[i] = (void *)(uintptr_t)(0x100000 + i);

    pthread_t th[RACE_WORKERS];
    const int cycles = 500;
    for (int c = 0; c < cycles; c++) {
        atomic_store_explicit(&g_race_go,   0, memory_order_release);
        atomic_store_explicit(&g_race_stop, 0, memory_order_release);
        for (int i = 0; i < RACE_WORKERS; i++)
            pthread_create(&th[i], NULL, race_worker, NULL);

        atomic_store_explicit(&g_race_go, 1, memory_order_release);
        march_dispatch_init(RACE_SLOTS);
        for (uint32_t id = 0; id < RACE_SLOTS; id++) {
            char h[65]; memset(h, '0' + (int)(id % 10), 64); h[64] = 0;
            march_dispatch_publish(id, g_race_expected[id], h, NULL, MARCH_NATIVE);
        }

        /* On a loaded or single-core machine no worker may have run since the
           first publish, and stopping here would leave the test with no pin to
           check.  Every slot is live now, so a worker that runs must pin one:
           wait for the first pin, but not forever, so an enter() that stopped
           returning published versions still fails the check below. */
        for (int ms = 0; ms < 10000 &&
                         atomic_load_explicit(&g_race_ok, memory_order_relaxed) == 0; ms++)
            usleep(1000);

        atomic_store_explicit(&g_race_stop, 1, memory_order_release);
        for (int i = 0; i < RACE_WORKERS; i++)
            pthread_join(th[i], NULL);
        march_dispatch_shutdown();
    }

    long bad  = atomic_load(&g_race_bad);
    long ok   = atomic_load(&g_race_ok);
    long nul  = atomic_load(&g_race_null);
    CHECK(bad == 0, "enter() never returns a torn / never-published pointer during warmup");
    /* Sanity: the race actually exercised both paths (some pins, some warmup
       fallbacks); otherwise the test isn't proving anything. */
    CHECK(ok > 0,  "enter() pinned at least some fully-published versions");
    if (g_failed == 0)
        printf("PASS: test_startup_publish_enter_race (ok=%ld null_fallback=%ld torn=%ld)\n",
               ok, nul, bad);
}

/* ── 8. retire-before-dlclose (deterministic) ─────────────────────────────
 * Reclaim used to do: refs==0 check -> dlclose -> ... -> live=0.  A reader that
 * passed its live check just before the refs check could pin and re-validate
 * while dlclose was running (live still 1) and get a fn_ptr into the unloading
 * .so.  enter_gen selects a NON-current version by epoch, so from inside the
 * close hook we can play that reader exactly: it must not be handed the
 * version whose handle is being closed. */
static void *H_OLD = (void *)0xA0A0;
static void *H_NEW = (void *)0xB0B0;
static int   g_hook_calls = 0;
static void *g_hook_reader_fn = NULL;
static uint64_t g_hook_refs_at_close = 0;

static void close_hook_reader(void *handle) {
    g_hook_calls++;
    if (handle != H_OLD) return;
    g_hook_refs_at_close = march_dispatch_refs(0, 0);
    uint32_t v = 99;
    g_hook_reader_fn = march_dispatch_enter_gen(0, 1, &v);  /* wants epoch 1 = v0 */
    if (g_hook_reader_fn) march_dispatch_leave(0, v);
}

/* Make [e] the current epoch the way an activation does (reserve its entry,
 * then advance), so older epochs lose the current-role pin. */
static void advance_to(uint32_t e) {
    CHECK(march_epoch_reserve(e) == 0, "epoch entry reserved");
    march_epoch_advance(e);
}

static void test_reclaim_retires_before_dlclose(void) {
    march_epoch_reset_for_test();
    march_dispatch_init(1);
    march_dispatch_set_close_hook(close_hook_reader);
    g_hook_calls = 0; g_hook_reader_fn = NULL;

    CHECK(march_dispatch_publish_epoch(0, FN1, H1, NULL, MARCH_NATIVE, 1) == 0, "v0 at slot 0");
    march_dispatch_set_handle(0, 0, H_OLD);
    CHECK(march_dispatch_publish_epoch(0, FN2, H2, NULL, MARCH_NATIVE, 2) == 1, "v1 at slot 1");
    march_dispatch_set_handle(0, 1, H_NEW);
    CHECK(march_dispatch_publish_epoch(0, FN3, H2, NULL, MARCH_NATIVE, 3) == 2, "v2 at slot 2");
    march_dispatch_set_handle(0, 2, H_NEW);
    advance_to(3);   /* nothing is pinned to epochs 1 or 2 any more */

    /* Before the reclaim, an epoch-1 caller legitimately reaches v0. */
    uint32_t v = 99;
    CHECK(march_dispatch_enter_gen(0, 1, &v) == FN1 && v == 0, "epoch-1 caller reaches v0");
    march_dispatch_leave(0, v);

    /* Fourth publish reclaims slot 0 (the lowest reclaimable epoch) and
       closes H_OLD. */
    int idx = march_dispatch_publish_epoch(0, FN4, H1, NULL, MARCH_NATIVE, 4);
    CHECK(idx == 0, "fourth publish reclaims slot 0");
    CHECK(g_hook_calls == 1, "reclaim closed exactly one handle");
    CHECK(g_hook_refs_at_close == 0, "no pin on v0 when its handle is closed");
    CHECK(g_hook_reader_fn != FN1,
          "a reader racing the close is NOT handed the closing version's fn_ptr");
    CHECK(march_dispatch_refs(0, 0) == 0 && march_dispatch_refs(0, 1) == 0,
          "hook reader's pins balanced");

    march_dispatch_set_close_hook(NULL);
    for (uint32_t i = 0; i < MARCH_MAX_LIVE_VERSIONS; i++)
        march_dispatch_set_handle(0, i, NULL);  /* fake handles: keep shutdown off dlclose */
    march_dispatch_shutdown();
    march_epoch_reset_for_test();
    if (g_failed == 0) printf("PASS: test_reclaim_retires_before_dlclose\n");
}

/* A reclaimed version's image is retained, never dlclose'd: its closures,
 * statics and closure-drop table entries may still point into it
 * (specs/progress/2026-10-13-hcr-reclaimed-patch-unmaps-live-closure-code.md).
 * With no close hook installed, the fake handles below would crash a real
 * dlclose; the default path must only count them, at reclaim and at
 * shutdown alike. */
static void test_reclaim_retains_image(void) {
    march_epoch_reset_for_test();
    march_dispatch_init(1);
    march_dispatch_set_close_hook(NULL);
    uint64_t r0 = march_dispatch_retained_images();
    CHECK(march_dispatch_publish_epoch(0, FN1, H1, NULL, MARCH_NATIVE, 1) == 0, "v0 at slot 0");
    march_dispatch_set_handle(0, 0, H_OLD);
    CHECK(march_dispatch_publish_epoch(0, FN2, H2, NULL, MARCH_NATIVE, 2) == 1, "v1 at slot 1");
    march_dispatch_set_handle(0, 1, H_NEW);
    CHECK(march_dispatch_publish_epoch(0, FN3, H2, NULL, MARCH_NATIVE, 3) == 2, "v2 at slot 2");
    advance_to(3);
    CHECK(march_dispatch_publish_epoch(0, FN4, H1, NULL, MARCH_NATIVE, 4) == 0,
          "fourth publish reclaims slot 0");
    CHECK(march_dispatch_retained_images() == r0 + 1, "reclaim retained H_OLD's image");
    march_dispatch_shutdown();   /* slot 1 still holds H_NEW: retained, not closed */
    CHECK(march_dispatch_retained_images() == r0 + 2, "shutdown retained the live image");
    march_epoch_reset_for_test();
    if (g_failed == 0) printf("PASS: test_reclaim_retains_image\n");
}

/* ── 9. retire-before-dlclose under real threads ──────────────────────────
 * Publish k installs fn k / handle k with epoch k.  Readers aim enter_gen at
 * epoch k-1: the non-current version, i.e. the NEXT one to be reclaimed.  The
 * close hook marks handle k closed; a reader that is still pinned to fn k when
 * it re-checks that flag has held a pin across the close = the bug. */
/* Not a fixed publish count: on CI's macos-15 runner a fixed 50k publishes
 * finished before any reader was scheduled (pins=0, blocked=0; the vacuity
 * guards below caught it).  Readers now signal they are running before the
 * publisher starts, and the publisher runs until the race has demonstrably
 * been exercised (MIN_PUBS publishes, MIN_PINS pins and at least one publish
 * that found its reclaim candidate pinned), bounded ONLY by a wall-clock
 * deadline.  There used to be a publish cap too (1M): on a loaded ubuntu
 * runner the publisher hit it in ~2 s with pins=643, the readers simply not
 * scheduled yet, and the pin guard failed although nothing was wrong.  Slow
 * readers now extend the run instead: once the publish-side targets are met
 * the publisher keeps publishing but sleeps between bursts, handing the CPU
 * to the readers, and the guard fails only if the deadline passes with too
 * few pins.  Without a publish cap k is unbounded, so the closed flags live
 * in a ring indexed by k modulo RECL_CLOSED_RING, each entry cleared before
 * its next occupant is published; at most MARCH_MAX_LIVE_VERSIONS versions
 * are live (pinnable) at once, so a reader can never see a recycled flag.
 *
 * The blocked publish is made to happen by a HANDSHAKE, not left to chance.
 * The free-running readers alone overlapped a publish only by luck: on busy
 * macOS runners 1M publishes and ~28k pins went by with blocked=0 (twice), so
 * the vacuity guard failed while the correctness check passed.  Removing the
 * guard would let this test pass without ever racing, so instead one extra
 * thread, recl_holder, takes pins on BOTH non-current versions at once and
 * HOLDS them until the publisher reports a blocked publish.  The ring has
 * MARCH_MAX_LIVE_VERSIONS (3) slots: current plus those two, so with both
 * pinned no slot is free or reclaimable and the publisher's next attempt must
 * come back -1 -- through version_reclaimable's refs filter, or through the
 * retire-then-recheck Dekker path if the pin landed mid-reclaim.  Either way
 * the publisher counts it and the holder lets go.  The guard below therefore
 * fails only if pinning genuinely does not keep a version from reclaim, which
 * is the property under test (checked by making readers skip the pin: the
 * guard then fires). */
#define RECL_READERS   4
#define RECL_MIN_PUBS  20000
#define RECL_MIN_PINS  10000
#define RECL_DEADLINE_S 10
#define RECL_CLOSED_RING (1u << 16)          /* power of two, >> live versions */
static _Atomic uint32_t g_recl_k       = 0;
static _Atomic int      g_recl_stop    = 0;
static _Atomic int      g_recl_started = 0;
static _Atomic long     g_recl_bad     = 0;
static _Atomic long     g_recl_pins    = 0;
static _Atomic long     g_recl_blocked = 0;   /* publisher's blocked count, for recl_holder */
static _Atomic long     g_recl_held    = 0;   /* holder handshakes completed */
static _Atomic uint8_t  g_recl_closed[RECL_CLOSED_RING];

static void *recl_fn(uint32_t k)     { return (void *)(0x100000u + (uintptr_t)16u * k); }
static void *recl_handle(uint32_t k) { return (void *)(0x900000u + (uintptr_t)16u * k); }

/* Version k's closed flag (see RECL_CLOSED_RING above). */
static _Atomic uint8_t *recl_closed(uint32_t k) {
    return &g_recl_closed[k & (RECL_CLOSED_RING - 1)];
}

static void recl_close_hook(void *handle) {
    uint32_t k = (uint32_t)(((uintptr_t)handle - 0x900000u) / 16u);
    atomic_store_explicit(recl_closed(k), 1, memory_order_seq_cst);
}

static void *recl_reader(void *arg) {
    (void)arg;
    atomic_fetch_add_explicit(&g_recl_started, 1, memory_order_release);
    unsigned iter = 0;
    while (!atomic_load_explicit(&g_recl_stop, memory_order_acquire)) {
        if ((++iter & 63) == 0) sched_yield();   /* don't starve the publisher */
        uint32_t k = atomic_load_explicit(&g_recl_k, memory_order_acquire);
        if (k < 2) continue;
        uint32_t v;
        void *fn = march_dispatch_enter_gen(0, k - 1, &v);
        if (!fn) continue;
        uint32_t got = (uint32_t)(((uintptr_t)fn - 0x100000u) / 16u);
        atomic_fetch_add_explicit(&g_recl_pins, 1, memory_order_relaxed);
        for (volatile int i = 0; i < 50; i++) { }       /* "call" into the .so */
        /* Now and then give the CPU away WHILE PINNED.  Without this the pin
         * window is so short that on CI's ubuntu runner 1M publishes never
         * once met a pinned candidate (blocked=0, pins=249860): the readers and
         * the publisher simply never overlapped.  Yielding inside the window
         * makes the overlap happen by construction on a busy or small box. */
        if ((iter & 7) == 0) sched_yield();
        if (atomic_load_explicit(recl_closed(got), memory_order_seq_cst))
            atomic_fetch_add_explicit(&g_recl_bad, 1, memory_order_relaxed);
        march_dispatch_leave(0, v);
    }
    return NULL;
}

/* A pinned version's number, for the closed-flag check. */
static uint32_t recl_k_of(void *fn) {
    return (uint32_t)(((uintptr_t)fn - 0x100000u) / 16u);
}

/* The handshake half of the race (see the block comment above): pin both
 * non-current versions, hold them until the publisher has seen a blocked
 * publish, then check neither was closed under us and let go.  Runs until
 * one handshake completes or the publisher stops. */
static void *recl_holder(void *arg) {
    (void)arg;
    atomic_fetch_add_explicit(&g_recl_started, 1, memory_order_release);
    while (!atomic_load_explicit(&g_recl_stop, memory_order_acquire)
           && atomic_load_explicit(&g_recl_held, memory_order_acquire) == 0) {
        uint32_t k = atomic_load_explicit(&g_recl_k, memory_order_acquire);
        if (k < 3) { sched_yield(); continue; }
        uint32_t va, vb;
        void *fa = march_dispatch_enter_gen(0, k - 1, &va);
        if (!fa) continue;
        void *fb = march_dispatch_enter_gen(0, k - 2, &vb);
        if (!fb) { march_dispatch_leave(0, va); continue; }
        /* Both pins validated live, so neither slot can be recycled while we
         * hold it; if neither is current now, neither can become current
         * (a publish only ever installs into a free or reclaimed slot). */
        uint32_t cur = march_dispatch_current(0);
        if (va == vb || va == cur || vb == cur) {
            march_dispatch_leave(0, vb);
            march_dispatch_leave(0, va);
            continue;
        }
        atomic_fetch_add_explicit(&g_recl_pins, 2, memory_order_relaxed);
        long before = atomic_load_explicit(&g_recl_blocked, memory_order_acquire);
        while (atomic_load_explicit(&g_recl_blocked, memory_order_acquire) == before
               && !atomic_load_explicit(&g_recl_stop, memory_order_acquire))
            sched_yield();
        if (atomic_load_explicit(recl_closed(recl_k_of(fa)), memory_order_seq_cst))
            atomic_fetch_add_explicit(&g_recl_bad, 1, memory_order_relaxed);
        if (atomic_load_explicit(recl_closed(recl_k_of(fb)), memory_order_seq_cst))
            atomic_fetch_add_explicit(&g_recl_bad, 1, memory_order_relaxed);
        march_dispatch_leave(0, vb);
        march_dispatch_leave(0, va);
        if (atomic_load_explicit(&g_recl_blocked, memory_order_acquire) != before)
            atomic_fetch_add_explicit(&g_recl_held, 1, memory_order_release);
    }
    return NULL;
}

static void test_reclaim_race_threads(void) {
    march_epoch_reset_for_test();
    march_dispatch_init(1);
    march_dispatch_set_close_hook(recl_close_hook);
    pthread_t th[RECL_READERS + 1];
    for (int i = 0; i < RECL_READERS; i++) pthread_create(&th[i], NULL, recl_reader, NULL);
    pthread_create(&th[RECL_READERS], NULL, recl_holder, NULL);

    while (atomic_load_explicit(&g_recl_started, memory_order_acquire) < RECL_READERS + 1)
        sched_yield();

    struct timespec t0, now;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    long blocked = 0;
    int deadline_hit = 0;
    uint32_t k = 1;
    /* Counts attempts, not publishes: a blocked attempt does not advance k,
       so a deadline keyed on k alone would never be checked while blocked. */
    for (unsigned long attempt = 1;; attempt++) {
        int pubs_done = k > RECL_MIN_PUBS && blocked > 0;
        if (pubs_done
            && atomic_load_explicit(&g_recl_pins, memory_order_relaxed) >= RECL_MIN_PINS)
            break;
        if ((attempt & 1023) == 0) {
            clock_gettime(CLOCK_MONOTONIC, &now);
            if (now.tv_sec - t0.tv_sec >= RECL_DEADLINE_S) { deadline_hit = 1; break; }
            sched_yield();                  /* let readers in on a small runner */
        }
        /* Publish side done, readers behind (starved on a loaded runner):
           keep the race going, but mostly get out of their way. */
        if (pubs_done && (attempt & 63) == 0) {
            struct timespec nap = { 0, 200 * 1000 };   /* 200 us */
            nanosleep(&nap, NULL);
        }
        /* k's closed flag last belonged to k - RECL_CLOSED_RING, long gone. */
        atomic_store_explicit(recl_closed(k), 0, memory_order_seq_cst);
        int idx = march_dispatch_publish_epoch(0, recl_fn(k), H1, NULL, MARCH_NATIVE, k);
        if (idx < 0) {                      /* a reader holds the old version */
            blocked++;
            atomic_store_explicit(&g_recl_blocked, blocked, memory_order_release);
            sched_yield();
            continue;
        }
        march_dispatch_set_handle(0, (uint32_t)idx, recl_handle(k));
        /* Epoch k is now current, as an activation would leave it; the
           previous epochs keep no role pin, so only the readers' per-call
           refs stand between a version and its reclaim. */
        if (k > 1 && march_epoch_reserve(k) == 0) march_epoch_advance(k);
        atomic_store_explicit(&g_recl_k, k, memory_order_release);
        k++;
    }
    atomic_store_explicit(&g_recl_stop, 1, memory_order_release);
    for (int i = 0; i < RECL_READERS + 1; i++) pthread_join(th[i], NULL);

    long bad = atomic_load(&g_recl_bad), pins = atomic_load(&g_recl_pins);
    long held = atomic_load(&g_recl_held);
    CHECK(bad == 0, "no reader held a pin across its version's dlclose");
    /* The vacuity guards need parallelism: the holder handshake needs the
       publisher and the holder running at once.  Skip them on one CPU, loudly;
       the deterministic publish-blocked case above still covers the ordering. */
    if (sysconf(_SC_NPROCESSORS_ONLN) >= 2) {
        CHECK(pins >= RECL_MIN_PINS, "readers actually pinned reclaim candidates (else vacuous)");
        CHECK(blocked > 0, "some publishes found the candidate pinned (else no race exercised)");
    } else {
        printf("SKIP: test_reclaim_race_threads vacuity guards (single CPU online)\n");
    }
    march_dispatch_set_close_hook(NULL);
    for (uint32_t i = 0; i < MARCH_MAX_LIVE_VERSIONS; i++) march_dispatch_set_handle(0, i, NULL);
    march_dispatch_shutdown();
    march_epoch_reset_for_test();
    printf("%s: test_reclaim_race_threads (publishes=%u pins=%ld blocked_publishes=%ld "
           "holder_handshakes=%ld overlap=%ld%s)\n",
           bad == 0 ? "PASS" : "FAIL", k - 1, pins, blocked, held, bad,
           deadline_hit ? " deadline_hit" : "");
}

/* ── 9b. a version's epoch is written before it can become live ───────────
 * (#551's fix, kept by staging; DD review step 6, item 3:
 * specs/progress/2026-09-25-dd-review-step6-untested-behaviours.md.)
 * A reused ring slot still carries its previous occupant's epoch until the
 * stage rewrites it.  If that store came after the `live` release (the
 * original bug's shape), enter_gen could select the NEW code by the OLD
 * epoch: a unit at epoch E would run a version published at a later epoch.
 *
 * One thread publishes epoch after epoch through stage + commit (so the two
 * non-baseline slots are reclaimed and reused every time); readers call
 * enter_gen at recent epochs and check the invariant "the version returned
 * is never newer than the caller's epoch".  A reader holds a ref on the
 * epoch-0 baseline for the whole run, so a live version <= every caller
 * epoch always exists and enter_gen never falls back to `current` (which
 * could legitimately be newer). */
#define EBL_READERS 3
#define EBL_PUBLISHES 200000
#define EBL_DEADLINE_S 5
static _Atomic uint32_t g_ebl_k;          /* newest committed epoch */
static _Atomic int      g_ebl_stop;
static _Atomic long     g_ebl_bad, g_ebl_checks;
static void *ebl_fn(uint32_t k) { return (void *)(uintptr_t)(0x200000u + 16u * k); }
static uint32_t ebl_k_of(void *fn) { return (uint32_t)(((uintptr_t)fn - 0x200000u) / 16u); }

static void *ebl_reader(void *arg) {
    uint32_t seed = (uint32_t)(uintptr_t)arg * 2654435761u + 1u;
    while (!atomic_load_explicit(&g_ebl_stop, memory_order_acquire)) {
        uint32_t k = atomic_load_explicit(&g_ebl_k, memory_order_acquire);
        if (k < 3) continue;
        seed = seed * 1103515245u + 12345u;
        uint32_t ce = k - 1 - (seed >> 16) % 2;      /* k-1 or k-2 */
        uint32_t v;
        void *fn = march_dispatch_enter_gen(0, ce, &v);
        if (!fn) continue;                           /* backed out of a retire */
        if (ebl_k_of(fn) > ce)
            atomic_fetch_add_explicit(&g_ebl_bad, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_ebl_checks, 1, memory_order_relaxed);
        march_dispatch_leave(0, v);
    }
    return NULL;
}

static void test_epoch_written_before_live_threads(void) {
    march_epoch_reset_for_test();
    march_dispatch_init(1);
    atomic_store(&g_ebl_k, 0); atomic_store(&g_ebl_stop, 0);
    atomic_store(&g_ebl_bad, 0); atomic_store(&g_ebl_checks, 0);
    CHECK(march_dispatch_publish(0, ebl_fn(0), H1, NULL, MARCH_NATIVE) == 0, "baseline at epoch 0");
    uint32_t base_v;
    CHECK(march_dispatch_enter(0, &base_v) == ebl_fn(0), "hold the baseline for the whole run");
    pthread_t th[EBL_READERS];
    for (int i = 0; i < EBL_READERS; i++)
        pthread_create(&th[i], NULL, ebl_reader, (void *)(uintptr_t)(i + 1));
    struct timespec t0, now;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    uint32_t k = 1;
    long retries = 0;
    for (unsigned long attempt = 1; k <= EBL_PUBLISHES; attempt++) {
        if ((attempt & 255) == 0) {
            clock_gettime(CLOCK_MONOTONIC, &now);
            if (now.tv_sec - t0.tv_sec >= EBL_DEADLINE_S) break;
        }
        int idx = march_dispatch_stage(0, ebl_fn(k), H1, NULL, MARCH_NATIVE, k);
        if (idx < 0) { retries++; sched_yield(); continue; }   /* a reader holds it */
        march_dispatch_commit(0, (uint32_t)idx);
        /* Epoch k is now current, as an activation would leave it (the
           reclaim race test's discipline). */
        if (k > 1 && march_epoch_reserve(k) == 0) march_epoch_advance(k);
        atomic_store_explicit(&g_ebl_k, k, memory_order_release);
        k++;
    }
    atomic_store_explicit(&g_ebl_stop, 1, memory_order_release);
    for (int i = 0; i < EBL_READERS; i++) pthread_join(th[i], NULL);
    march_dispatch_leave(0, base_v);
    long bad = atomic_load(&g_ebl_bad), checks = atomic_load(&g_ebl_checks);
    CHECK(bad == 0, "enter_gen never returned a version newer than the caller's epoch");
    CHECK(checks > 1000, "readers actually ran (else vacuous)");
    CHECK(k > 1000, "the slots were reused many times (else vacuous)");
    march_dispatch_shutdown();
    march_epoch_reset_for_test();
    printf("%s: test_epoch_written_before_live_threads (publishes=%u checks=%ld "
           "retries=%ld newer_than_caller=%ld)\n",
           bad == 0 ? "PASS" : "FAIL", k - 1, checks, retries, bad);
}

/* ── 10. the per-slot reclaim condition (II.4.2) ──────────────────────────
 * Slot history: v0 baseline (epoch 0), v1 changed at epoch 2, v2 changed at
 * epoch 6 (current).  A unit pinned to epoch 5 resolves to v1 ("newest at or
 * before 5").  Epoch 2 itself has NO pins.  The wrong rule ("a version is free
 * when its own epoch is retired") would reclaim v1 and unmap the code the
 * epoch-5 unit is running; the right one keeps it: 5 lies in [2, 6).  v0 is
 * kept by a call in flight (refs), which blocks both rules, so v1 is the only
 * candidate the wrong rule could take.  Checked RED under the wrong rule. */
static void test_reclaim_respects_newer_pinned_epoch(void) {
    march_epoch_reset_for_test();
    march_dispatch_init(1);
    CHECK(march_dispatch_publish(0, FN1, H1, NULL, MARCH_NATIVE) == 0, "baseline at epoch 0");
    advance_to(2);
    CHECK(march_dispatch_publish_epoch(0, FN2, H2, NULL, MARCH_NATIVE, 2) == 1, "v1 at epoch 2");
    CHECK(march_epoch_pin(1) == -1, "epoch 1 lost its holder when 2 became current");
    advance_to(5);
    CHECK(march_epoch_pin(5) == 0, "a unit pins epoch 5");
    advance_to(6);
    CHECK(march_dispatch_publish_epoch(0, FN3, H1, NULL, MARCH_NATIVE, 6) == 2, "v2 at epoch 6");
    CHECK(march_epoch_pins(2) == 0, "epoch 2 itself has no pins");
    CHECK(march_epoch_pins(5) == 1, "epoch 5 has one unit");

    /* Keep v0 alive with a call in flight. */
    uint32_t v0 = 99;
    CHECK(march_dispatch_enter_gen(0, 1, &v0) == FN1 && v0 == 0, "a call holds v0");

    uint32_t v = 99;
    CHECK(march_dispatch_enter_gen(0, 5, &v) == FN2 && v == 1,
          "the epoch-5 unit resolves to the epoch-2 version");
    march_dispatch_leave(0, v);

    CHECK(!march_dispatch_can_stage(0),
          "no version reclaimable: v1 is in use by epoch 5, v0 by a call");
    CHECK(march_dispatch_publish_epoch(0, FN4, H2, NULL, MARCH_NATIVE, 7) == -1,
          "the publish waits instead of reclaiming the epoch-2 version");
    CHECK(march_dispatch_live(0, 1), "the epoch-2 version is still live");
    CHECK(march_dispatch_enter_gen(0, 5, &v) == FN2 && v == 1,
          "the epoch-5 unit still reaches it");
    march_dispatch_leave(0, v);

    march_epoch_unpin(5);   /* the unit exits */
    CHECK(march_dispatch_can_stage(0), "with epoch 5 retired, v1 is reclaimable");
    CHECK(march_dispatch_publish_epoch(0, FN4, H2, NULL, MARCH_NATIVE, 7) == 1,
          "the waiting publish reclaims v1, not v0");
    CHECK(march_dispatch_live(0, 0), "v0 (its call still in flight) survives");
    march_dispatch_leave(0, v0);
    march_dispatch_shutdown();
    march_epoch_reset_for_test();
    if (g_failed == 0) printf("PASS: test_reclaim_respects_newer_pinned_epoch\n");
}

/* ── 11. equal epochs prefer current ─────────────────────────────────────── */
static void test_equal_epochs_prefer_current(void) {
    march_epoch_reset_for_test();
    march_dispatch_init(1);
    march_dispatch_publish(0, FN1, H1, NULL, MARCH_NATIVE);   /* epoch 0 */
    march_dispatch_publish(0, FN2, H2, NULL, MARCH_NATIVE);   /* epoch 0, current */
    uint32_t v;
    CHECK(march_dispatch_enter_gen(0, 1, &v) == FN2 && v == 1,
          "an epoch-less redeploy is what every unit sees");
    march_dispatch_leave(0, v);
    CHECK(march_dispatch_enter_unit(0, &v) == FN2,
          "enter_unit with no proc follows current");
    march_dispatch_leave_unit(0, v);
    march_dispatch_shutdown();
}

/* ── 12. staged versions are invisible ───────────────────────────────────── */
static void test_staged_version_invisible(void) {
    march_epoch_reset_for_test();
    march_dispatch_init(1);
    march_dispatch_publish(0, FN1, H1, NULL, MARCH_NATIVE);
    int idx = march_dispatch_stage(0, FN2, H2, NULL, MARCH_NATIVE, 3);
    CHECK(idx == 1, "stage takes the free slot");
    uint32_t v;
    CHECK(march_dispatch_enter(0, &v) == FN1, "enter does not see the staged version");
    march_dispatch_leave(0, v);
    CHECK(march_dispatch_enter_gen(0, 9, &v) == FN1,
          "enter_gen at a later epoch does not see it either");
    march_dispatch_leave(0, v);
    CHECK(march_dispatch_can_stage(0), "a staged slot is not counted as free, one left");
    CHECK(march_dispatch_stage(0, FN3, H1, NULL, MARCH_NATIVE, 3) == 2, "second stage");
    march_dispatch_unstage(0, 2);
    march_dispatch_commit(0, (uint32_t)idx);
    CHECK(march_dispatch_current(0) == 1, "commit makes it current");
    CHECK(march_dispatch_enter_gen(0, 3, &v) == FN2, "and selectable at its epoch");
    march_dispatch_leave(0, v);
    CHECK(march_dispatch_enter_gen(0, 2, &v) == FN1, "older units keep the old version");
    march_dispatch_leave(0, v);
    march_dispatch_shutdown();
}

/* ── 13. the pin table ────────────────────────────────────────────────────── */
static void test_epoch_pin_table(void) {
    march_epoch_reset_for_test();
    CHECK(march_epoch_current() == MARCH_EPOCH_BASE, "fresh process starts at the base epoch");
    CHECK(march_epoch_pins(MARCH_EPOCH_BASE) == 1, "the current role holds one pin");
    CHECK(march_epoch_next(0) == MARCH_EPOCH_BASE + 1, "next is above current");
    CHECK(march_epoch_next(40) == 40, "a larger client epoch is kept");
    CHECK(march_epoch_pin(7) == -1, "an epoch with no holder cannot be pinned");
    CHECK(march_epoch_pin(MARCH_EPOCH_BASE) == 0, "the current epoch can");
    advance_to(2);
    CHECK(march_epoch_pins(MARCH_EPOCH_BASE) == 1, "advance dropped only the role pin");
    march_epoch_unpin(MARCH_EPOCH_BASE);
    CHECK(march_epoch_pins(MARCH_EPOCH_BASE) == 0, "epoch 1 retired");
    CHECK(march_epoch_pin(MARCH_EPOCH_BASE) == -1, "and cannot be revived by a pin");
    /* Fill the table: 8 entries, 2 is current; pin 3..9 so none can recycle. */
    for (uint32_t e = 3; e <= 9; e++) CHECK(march_epoch_reserve(e) == 0, "reserve");
    CHECK(march_epoch_reserve(10) == -1, "a full table refuses a new epoch");
    uint32_t eps[MARCH_EPOCH_PIN_SLOTS]; int64_t cnt[MARCH_EPOCH_PIN_SLOTS];
    CHECK(march_epoch_pin_table(eps, cnt, MARCH_EPOCH_PIN_SLOTS) == MARCH_EPOCH_PIN_SLOTS,
          "the snapshot lists every pinned epoch");
    march_epoch_unpin(3);
    CHECK(march_epoch_reserve(10) == 0, "a retired entry is reused");
    march_epoch_reset_for_test();
    if (g_failed == 0) printf("PASS: test_epoch_pin_table\n");
}

static void test_count_and_names(void) {
    march_dispatch_init(4);
    CHECK(march_dispatch_count() == 4, "count is 4 after init(4)");
    CHECK(march_dispatch_base_count() == 4, "base_count is 4 after init(4)");
    march_dispatch_register_name(2, "A.f");
    CHECK(march_dispatch_id_to_name(2) != NULL
          && strcmp(march_dispatch_id_to_name(2), "A.f") == 0, "id 2 is named A.f");
    CHECK(march_dispatch_id_to_name(3) == NULL, "unnamed id has no name");
    CHECK(march_dispatch_id_to_name(4) == NULL, "out-of-range id has no name");
    march_dispatch_shutdown();
    CHECK(march_dispatch_count() == 0, "count is 0 after shutdown");
    march_dispatch_init(4);
    CHECK(march_dispatch_id_to_name(2) == NULL, "re-init clears the old names");
    march_dispatch_shutdown();
    if (g_failed == 0) printf("PASS: test_count_and_names\n");
}

/* ── Runtime slot registration: the table grows past its base slots ────── */

static void test_reserve_and_publish(void) {
    march_dispatch_init(4);
    CHECK(march_dispatch_ensure_capacity(1) == 0, "room for one more slot");
    CHECK(march_dispatch_reserve_slot() == 4, "the first reserved id is base_count");
    CHECK(march_dispatch_count() == 5, "count includes the reserved id");
    CHECK(march_dispatch_base_count() == 4, "base_count is unchanged");
    uint32_t id = 99;
    CHECK(march_dispatch_name_to_id("New.f", &id) == 0, "a reserved id is not findable by name");
    char name[] = "New.f";
    march_dispatch_publish_name(4, name);
    CHECK(march_dispatch_name_to_id("New.f", &id) == 1 && id == 4, "published name finds id 4");
    const char *n = march_dispatch_id_to_name(4);
    CHECK(n && strcmp(n, "New.f") == 0, "id 4 is named New.f");
    CHECK(n != name, "the published name is a copy");
    march_dispatch_shutdown();
    if (g_failed == 0) printf("PASS: test_reserve_and_publish\n");
}

static void test_unpublished_slot_is_inert(void) {
    march_dispatch_init(4);
    CHECK(march_dispatch_ensure_capacity(1) == 0, "room for one more slot");
    CHECK(march_dispatch_reserve_slot() == 4, "reserved id 4");
    uint32_t v = 99;
    CHECK(march_dispatch_enter(4, &v) == NULL, "enter on a vacant reserved slot is NULL");
    CHECK(march_dispatch_enter_gen(4, 7, &v) == NULL, "enter_gen on a vacant reserved slot is NULL");
    CHECK(march_dispatch_can_stage(4) == 1, "a reserved slot can be staged");
    CHECK(march_dispatch_publish(4, FN1, H1, S1, MARCH_NATIVE) == 0, "publish into a reserved slot");
    CHECK(march_dispatch_enter(4, &v) == FN1, "enter reaches the published version");
    march_dispatch_leave(4, v);
    march_dispatch_shutdown();
    if (g_failed == 0) printf("PASS: test_unpublished_slot_is_inert\n");
}

#define GROW_N 2500
static void test_growth_crosses_chunks(void) {
    march_dispatch_init(4);
    char buf[32];
    /* ids 4 and 5 first, so a name in the first chunk exists before the
     * table grows across chunks. */
    for (int i = 0; i < 2; i++) {
        CHECK(march_dispatch_ensure_capacity(1) == 0, "capacity");
        uint32_t id = march_dispatch_reserve_slot();
        snprintf(buf, sizeof buf, "Grow.f%d", i);
        march_dispatch_publish_name(id, buf);
    }
    const char *name5 = march_dispatch_id_to_name(5);
    CHECK(name5 && strcmp(name5, "Grow.f1") == 0, "id 5 named before growth");
    uint32_t prev = 5, last = 5;
    int consecutive = 1;
    for (int i = 2; i < GROW_N; i++) {
        if (march_dispatch_ensure_capacity(1) != 0) { CHECK(0, "capacity while growing"); break; }
        uint32_t id = march_dispatch_reserve_slot();
        if (id != prev + 1) consecutive = 0;
        prev = id; last = id;
        snprintf(buf, sizeof buf, "Grow.f%d", i);
        march_dispatch_publish_name(id, buf);
    }
    CHECK(consecutive, "reserved ids are consecutive");
    CHECK(last == 4 + GROW_N - 1, "the last id is base + N - 1");
    CHECK(march_dispatch_count() == 4 + GROW_N, "count covers every reserved id");
    CHECK(march_dispatch_id_to_name(5) == name5 && strcmp(name5, "Grow.f1") == 0,
          "id 5's name survives growth (chunks never move)");
    uint32_t id = 0;
    snprintf(buf, sizeof buf, "Grow.f%d", GROW_N - 1);
    CHECK(march_dispatch_name_to_id(buf, &id) == 1 && id == last, "the last name finds the last id");
    CHECK(march_dispatch_publish(last, FN2, H2, S2, MARCH_NATIVE) == 0, "publish on the last id");
    uint32_t v = 99;
    CHECK(march_dispatch_enter(last, &v) == FN2, "enter on the last id");
    march_dispatch_leave(last, v);
    CHECK(march_dispatch_refs(last, v) == 0, "leave on the last id");
    march_dispatch_shutdown();
    if (g_failed == 0) printf("PASS: test_growth_crosses_chunks\n");
}

static void test_capacity_limit(void) {
    march_dispatch_init(4);
    march_dispatch_set_max_slots_for_test(6);
    CHECK(march_dispatch_ensure_capacity(2) == 0, "two slots fit under a limit of 6");
    CHECK(march_dispatch_ensure_capacity(3) == MARCH_DISPATCH_CAP_LIMIT, "three do not");
    CHECK(march_dispatch_count() == 4, "a refusal leaves count unchanged");
    march_dispatch_set_max_slots_for_test(0);
    CHECK(march_dispatch_ensure_capacity(3) == 0, "0 restores the default limit");
    march_dispatch_shutdown();
    if (g_failed == 0) printf("PASS: test_capacity_limit\n");
}

static void test_resolve_cell(void) {
    march_dispatch_init(4);
    march_dispatch_register_name(2, "Known.f");
    _Atomic(uint32_t) cell = 0;
    march_dispatch_resolve_cell("Known.f", &cell);
    CHECK(atomic_load(&cell) == 2, "a known name fills the cell");
    atomic_store(&cell, 0);
    march_dispatch_resolve_cell("Unknown.f", &cell);
    CHECK(atomic_load(&cell) == 0, "an unknown name leaves a 0 cell alone");
    atomic_store(&cell, 7);
    march_dispatch_resolve_cell("Unknown.f", &cell);
    CHECK(atomic_load(&cell) == 7, "an unknown name leaves a 7 cell alone");
    march_dispatch_shutdown();
    if (g_failed == 0) printf("PASS: test_resolve_cell\n");
}

/* One writer grows the table (reserve, publish a version, publish the name)
 * while readers look names up and enter what they find: a name is never
 * findable before its slot holds a version (D3). */
#define GUR_READERS 4
#define GUR_GROWS   4000
#define GUR_REPS    20
static _Atomic int  g_gur_stop;
static _Atomic long g_gur_hits;
static _Atomic long g_gur_bad;

static void *gur_reader(void *arg) {
    unsigned k = (unsigned)(uintptr_t)arg * 7919u;
    char buf[32];
    while (!atomic_load_explicit(&g_gur_stop, memory_order_acquire)) {
        k = k * 1103515245u + 12345u;
        int i = (int)((k >> 8) % GUR_GROWS);
        snprintf(buf, sizeof buf, "Gur.f%d", i);
        uint32_t id;
        if (!march_dispatch_name_to_id(buf, &id)) continue;
        uint32_t v;
        void *fn = march_dispatch_enter(id, &v);
        if (!fn) { atomic_fetch_add_explicit(&g_gur_bad, 1, memory_order_relaxed); continue; }
        if (fn != (void *)(uintptr_t)(0x200000 + i))
            atomic_fetch_add_explicit(&g_gur_bad, 1, memory_order_relaxed);
        march_dispatch_leave(id, v);
        atomic_fetch_add_explicit(&g_gur_hits, 1, memory_order_relaxed);
    }
    return NULL;
}

static void test_growth_under_readers(void) {
    char buf[32];
    for (int rep = 0; rep < GUR_REPS; rep++) {
        march_dispatch_init(4);
        atomic_store(&g_gur_stop, 0);
        pthread_t th[GUR_READERS];
        for (int i = 0; i < GUR_READERS; i++)
            pthread_create(&th[i], NULL, gur_reader, (void *)(uintptr_t)(i + 1));
        for (int i = 0; i < GUR_GROWS; i++) {
            if (march_dispatch_ensure_capacity(1) != 0) { CHECK(0, "capacity under readers"); break; }
            uint32_t id = march_dispatch_reserve_slot();
            march_dispatch_publish(id, (void *)(uintptr_t)(0x200000 + i), H1, S1, MARCH_NATIVE);
            snprintf(buf, sizeof buf, "Gur.f%d", i);
            march_dispatch_publish_name(id, buf);
        }
        atomic_store_explicit(&g_gur_stop, 1, memory_order_release);
        for (int i = 0; i < GUR_READERS; i++) pthread_join(th[i], NULL);
        march_dispatch_shutdown();
    }
    long bad = atomic_load(&g_gur_bad), hits = atomic_load(&g_gur_hits);
    CHECK(bad == 0, "no reader got NULL/wrong fn from an id it found by name");
    CHECK(hits > 0, "readers found published names (else vacuous)");
    if (g_failed == 0)
        printf("PASS: test_growth_under_readers (hits=%ld bad=%ld)\n", hits, bad);
}

/* The R8 trace hook: march_dispatch.c's definition is weak, so this one wins
 * and records every hit.  Covers the traced tail of enter and enter_gen
 * (enter_traced) on a base slot and on a grown one. */
static int      g_hits;
static uint32_t g_hit_id, g_hit_mask, g_hit_epoch;
/* Declared by its one runtime caller, march_trace.c, not in a header. */
int march_dispatch_trace_mask(uint32_t name_id, uint32_t set, uint32_t clear);
void march_trace_hit(uint32_t name_id, uint32_t mask, uint32_t epoch);
void march_trace_hit(uint32_t name_id, uint32_t mask, uint32_t epoch) {
    g_hits++; g_hit_id = name_id; g_hit_mask = mask; g_hit_epoch = epoch;
}

static void check_traced_enter(uint32_t id) {
    uint32_t v = 99;
    g_hits = 0;
    CHECK(march_dispatch_enter(id, &v) == FN1 && v == 0, "untraced enter");
    march_dispatch_leave(id, v);
    CHECK(g_hits == 0, "no hit while the slot is untraced");
    CHECK(march_dispatch_trace_mask(id, 5, 0) == 5, "trace mask set");
    v = 99;
    CHECK(march_dispatch_enter(id, &v) == FN1 && v == 0, "traced enter returns the version");
    CHECK(march_dispatch_refs(id, 0) == 1, "traced enter pins");
    march_dispatch_leave(id, v);
    CHECK(g_hits == 1 && g_hit_id == id && g_hit_mask == 5 && g_hit_epoch == 3,
          "traced enter reports id, mask and the version's epoch");
    v = 99;
    CHECK(march_dispatch_enter_gen(id, 4, &v) == FN1 && v == 0, "traced enter_gen");
    march_dispatch_leave(id, v);
    CHECK(g_hits == 2 && g_hit_id == id && g_hit_epoch == 3, "traced enter_gen reports the selected epoch");
    CHECK(march_dispatch_trace_mask(id, 0, 5) == 0, "trace mask cleared");
}

static void test_trace_hit(void) {
    march_dispatch_init(4);
    CHECK(march_dispatch_publish_epoch(2, FN1, H1, S1, MARCH_NATIVE, 3) == 0, "base publish");
    check_traced_enter(2);
    CHECK(march_dispatch_ensure_capacity(1) == 0, "capacity");
    uint32_t id = march_dispatch_reserve_slot();
    CHECK(march_dispatch_publish_epoch(id, FN1, H1, S1, MARCH_NATIVE, 3) == 0, "grown publish");
    check_traced_enter(id);
    march_dispatch_shutdown();
    if (g_failed == 0) printf("PASS: test_trace_hit\n");
}

static uint32_t born_slot_setup(int *idx1, int *idx2);

/* A trace hit reports the display epoch: a born slot's epoch-0 first
 * version is reported at its born epoch, a later version at its own. */
static void test_trace_hit_born_epoch(void) {
    int i1, i2;
    uint32_t s = born_slot_setup(&i1, &i2);
    march_dispatch_set_born_epoch(s, 4);
    CHECK(march_dispatch_trace_mask(s, 1, 0) == 1, "trace mask set");
    uint32_t v = 99;
    g_hits = 0;
    CHECK(march_dispatch_enter_gen(s, 3, &v) == FN1 && v == (uint32_t)i1, "epoch 3 reaches FN1");
    march_dispatch_leave(s, v);
    CHECK(g_hits == 1 && g_hit_epoch == 4, "FN1's hit reports the born epoch, not 0");
    CHECK(march_dispatch_enter_gen(s, 5, &v) == FN2 && v == (uint32_t)i2, "epoch 5 reaches FN2");
    march_dispatch_leave(s, v);
    CHECK(g_hits == 2 && g_hit_epoch == 5, "FN2's hit reports its ring epoch");
    march_dispatch_shutdown();
    march_epoch_reset_for_test();
    if (g_failed == 0) printf("PASS: test_trace_hit_born_epoch\n");
}

/* SLOTS images: distinct handles, each counted once. */
static void test_mapped_images(void) {
    static int a, b;
    uint64_t m0 = march_dispatch_mapped_images();
    march_dispatch_note_image(NULL);
    CHECK(march_dispatch_mapped_images() == m0, "a NULL handle is not an image");
    march_dispatch_note_image(&a);
    march_dispatch_note_image(&a);
    CHECK(march_dispatch_mapped_images() == m0 + 1, "one handle noted twice counts once");
    march_dispatch_note_image(&b);
    CHECK(march_dispatch_mapped_images() == m0 + 2, "a second handle counts");
    if (g_failed == 0) printf("PASS: test_mapped_images\n");
}

/* A refused ensure_capacity allocates nothing: a reserve after it (with the
 * limit lifted, which allocates nothing either) finds no chunk for the id and
 * aborts.  Run in a child, since the abort is the observable. */
static void test_refused_capacity_allocates_nothing(void) {
    march_dispatch_init(4);
    march_dispatch_set_max_slots_for_test(4);
    CHECK(march_dispatch_ensure_capacity(1) == MARCH_DISPATCH_CAP_LIMIT,
          "no room under a limit of base_count");
    CHECK(march_dispatch_count() == 4, "the refusal leaves count unchanged");
    fflush(NULL);
    pid_t pid = fork();
    if (pid == 0) {
        int fd = open("/dev/null", O_WRONLY);
        if (fd >= 0) dup2(fd, 2);
        march_dispatch_set_max_slots_for_test(0);
        (void)march_dispatch_reserve_slot();   /* aborts: no chunk was allocated */
        _exit(0);
    }
    int st = 0;
    CHECK(pid > 0 && waitpid(pid, &st, 0) == pid, "child ran");
    CHECK(WIFSIGNALED(st) && WTERMSIG(st) == SIGABRT,
          "a reserve after the refusal finds no chunk (the refusal allocated none)");
    march_dispatch_set_max_slots_for_test(0);
    CHECK(march_dispatch_ensure_capacity(1) == 0, "within the limit, capacity is granted");
    CHECK(march_dispatch_count() == 4, "count unchanged before reserve");
    CHECK(march_dispatch_reserve_slot() == 4, "and the next id is still base_count");
    march_dispatch_shutdown();
    if (g_failed == 0) printf("PASS: test_refused_capacity_allocates_nothing\n");
}

/* MARCH_TEST_DISPATCH_MAX_SLOTS, read by init, lowers the limit. */
static void test_max_slots_env(void) {
    setenv("MARCH_TEST_DISPATCH_MAX_SLOTS", "6", 1);
    march_dispatch_init(4);
    unsetenv("MARCH_TEST_DISPATCH_MAX_SLOTS");
    CHECK(march_dispatch_ensure_capacity(3) == MARCH_DISPATCH_CAP_LIMIT,
          "the env limit of 6 refuses 3 more slots");
    CHECK(march_dispatch_ensure_capacity(2) == 0, "and grants 2");
    march_dispatch_init(4);
    CHECK(march_dispatch_ensure_capacity(3) == 0, "a re-init without the env restores the default");
    march_dispatch_shutdown();
    if (g_failed == 0) printf("PASS: test_max_slots_env\n");
}

/* register_name is for base ids only: a grown slot's name must be
 * publish_name's copy (shutdown frees it). */
static void test_register_name_ignores_grown_ids(void) {
    march_dispatch_init(4);
    CHECK(march_dispatch_ensure_capacity(1) == 0, "capacity");
    uint32_t id = march_dispatch_reserve_slot();
    uint32_t got = 0;
    march_dispatch_register_name(id, "Grown.r");
    CHECK(march_dispatch_id_to_name(id) == NULL, "register_name leaves a grown slot unnamed");
    CHECK(march_dispatch_name_to_id("Grown.r", &got) == 0, "and does not make the name findable");
    march_dispatch_register_name(9, "Out.r");
    CHECK(march_dispatch_name_to_id("Out.r", &got) == 0, "nor for an id past count");
    march_dispatch_publish_name(id, "Grown.p");
    CHECK(march_dispatch_name_to_id("Grown.p", &got) == 1 && got == id,
          "publish_name still names the slot");
    march_dispatch_shutdown();
    if (g_failed == 0) printf("PASS: test_register_name_ignores_grown_ids\n");
}

/* ── A born slot's first version is staged at ring epoch 0 (D4) ────────── */

static void *FN5 = (void *)0x5555;

/* A reserved slot S: FN1 at epoch 0, then FN2 at epoch 5 (current 5). */
static uint32_t born_slot_setup(int *idx1, int *idx2) {
    march_dispatch_init(4);
    march_epoch_reset_for_test();
    CHECK(march_dispatch_ensure_capacity(1) == 0, "capacity");
    uint32_t s = march_dispatch_reserve_slot();
    *idx1 = march_dispatch_stage(s, FN1, H1, S1, MARCH_NATIVE, 0);
    CHECK(*idx1 >= 0, "FN1 staged at epoch 0");
    march_dispatch_commit(s, (uint32_t)*idx1);
    advance_to(5);
    *idx2 = march_dispatch_stage(s, FN2, H2, S1, MARCH_NATIVE, 5);
    CHECK(*idx2 >= 0 && *idx2 != *idx1, "FN2 staged at epoch 5");
    march_dispatch_commit(s, (uint32_t)*idx2);
    return s;
}

static void test_first_version_serves_older_epochs(void) {
    int i1, i2;
    uint32_t s = born_slot_setup(&i1, &i2);
    uint32_t v = 99;
    CHECK(march_dispatch_enter_gen(s, 3, &v) == FN1 && v == (uint32_t)i1,
          "an epoch-3 caller reaches the epoch-0 first version");
    march_dispatch_leave(s, v);
    CHECK(march_dispatch_enter_gen(s, 5, &v) == FN2 && v == (uint32_t)i2,
          "an epoch-5 caller reaches FN2");
    march_dispatch_leave(s, v);
    CHECK(march_dispatch_baseline_hash(s) && march_dispatch_baseline_hash(s)[0] == '\0',
          "a born slot's first stage sets no baseline hash");
    march_dispatch_shutdown();
    march_epoch_reset_for_test();
    if (g_failed == 0) printf("PASS: test_first_version_serves_older_epochs\n");
}

static void test_first_version_reclaim(void) {
    int i1, i2;
    uint32_t s = born_slot_setup(&i1, &i2);
    CHECK(march_epoch_reserve(3) == 0, "epoch 3 pinned");
    int i3 = march_dispatch_stage(s, FN3, H1, S1, MARCH_NATIVE, 6);
    /* The ring has MARCH_MAX_LIVE_VERSIONS (3) entries and a free one is
     * always picked before a reclaim, so FN3 takes the third, free index
     * whatever the pin does. The pin is tested by FN4 below, whose stage
     * finds the ring full; the unpinned control shows that check can fail. */
    CHECK(i3 >= 0 && i3 != i1 && i3 != i2, "FN3 takes the free third index");
    march_dispatch_commit(s, (uint32_t)i3);
    advance_to(6);   /* epoch 5 loses its role pin: FN2 becomes reclaimable */
    int i4 = march_dispatch_stage(s, FN4, H2, S1, MARCH_NATIVE, 7);
    CHECK(i4 == i2, "FN4 reclaims FN2's index, never FN1's while epoch 3 is pinned");
    march_dispatch_commit(s, (uint32_t)i4);
    uint32_t v = 99;
    CHECK(march_dispatch_enter_gen(s, 3, &v) == FN1, "epoch 3 still reaches FN1");
    march_dispatch_leave(s, v);
    march_epoch_unpin(3);
    int i5 = march_dispatch_stage(s, FN5, H1, S1, MARCH_NATIVE, 8);
    CHECK(i5 == i1, "after epoch 3 is unpinned, FN1's index is reused");
    march_dispatch_shutdown();
    march_epoch_reset_for_test();
    if (g_failed == 0) printf("PASS: test_first_version_reclaim\n");
}

/* The control for test_first_version_reclaim: the same steps with no epoch
 * pinned below 5. FN1 then has the lowest epoch of the reclaimable versions,
 * so FN4 takes ITS index. The pinned test's "FN4 reclaims FN2's index" passes
 * only because epoch 3's pin keeps FN1. */
static void test_first_version_reclaim_unpinned_control(void) {
    int i1, i2;
    uint32_t s = born_slot_setup(&i1, &i2);
    int i3 = march_dispatch_stage(s, FN3, H1, S1, MARCH_NATIVE, 6);
    CHECK(i3 >= 0 && i3 != i1 && i3 != i2, "FN3 takes the free third index");
    march_dispatch_commit(s, (uint32_t)i3);
    advance_to(6);
    int i4 = march_dispatch_stage(s, FN4, H2, S1, MARCH_NATIVE, 7);
    CHECK(i4 == i1, "with no older epoch pinned, FN4 reclaims FN1's index");
    march_dispatch_commit(s, (uint32_t)i4);
    march_dispatch_shutdown();
    march_epoch_reset_for_test();
    if (g_failed == 0) printf("PASS: test_first_version_reclaim_unpinned_control\n");
}

static void test_display_epoch(void) {
    int i1, i2;
    uint32_t s = born_slot_setup(&i1, &i2);
    CHECK(march_dispatch_born_epoch(s) == 0, "born_epoch is 0 until set");
    march_dispatch_set_born_epoch(s, 5);
    CHECK(march_dispatch_born_epoch(s) == 5, "born_epoch reads back");
    CHECK(march_dispatch_epoch(s, (uint32_t)i1) == 0, "FN1's ring epoch stays 0");
    CHECK(march_dispatch_display_epoch(s, (uint32_t)i1) == 5,
          "FN1 is displayed at the born epoch");
    CHECK(march_dispatch_display_epoch(s, (uint32_t)i2) == 5,
          "FN2 is displayed at its ring epoch");
    {
        uint32_t empty = 3u - (uint32_t)i1 - (uint32_t)i2;   /* never live */
        CHECK(!march_dispatch_live(s, empty), "the third ring index was never live");
        CHECK(march_dispatch_display_epoch(s, empty) == 0,
              "an empty ring index of a born slot displays 0, not the born epoch");
    }
    CHECK(march_dispatch_publish_epoch(2, FN1, H1, S1, MARCH_NATIVE, 3) == 0, "base publish");
    CHECK(march_dispatch_born_epoch(2) == 0, "a base slot has no born epoch");
    CHECK(march_dispatch_display_epoch(2, 0) == march_dispatch_epoch(2, 0)
          && march_dispatch_display_epoch(2, 0) == 3, "a base slot displays its ring epoch");
    CHECK(march_dispatch_publish(1, FN1, H1, S1, MARCH_NATIVE) == 0, "base baseline publish");
    CHECK(march_dispatch_display_epoch(1, 0) == 0, "a base slot's baseline displays 0");
    march_dispatch_shutdown();
    march_epoch_reset_for_test();
    if (g_failed == 0) printf("PASS: test_display_epoch\n");
}

static void test_slot_size(void) {
    CHECK(march_dispatch_slot_bytes() <= 1024, "a slot fits in 1 KiB");
    if (g_failed == 0)
        printf("PASS: test_slot_size (%zu bytes)\n", march_dispatch_slot_bytes());
}

int main(void) {
    test_first_publish_and_enter();
    test_leave_drops_refs();
    test_second_publish_advances_current();
    test_old_version_stays_pinned();
    test_publish_blocked_then_unblocked();
    test_impl_hash_stored();
    test_out_of_range_is_safe();
    test_name_registry();
    test_startup_publish_enter_race();
    test_reclaim_retires_before_dlclose();
    test_reclaim_retains_image();
    test_reclaim_race_threads();
    test_epoch_written_before_live_threads();
    test_reclaim_respects_newer_pinned_epoch();
    test_equal_epochs_prefer_current();
    test_staged_version_invisible();
    test_epoch_pin_table();
    test_count_and_names();
    test_reserve_and_publish();
    test_unpublished_slot_is_inert();
    test_growth_crosses_chunks();
    test_capacity_limit();
    test_resolve_cell();
    test_growth_under_readers();
    test_trace_hit();
    test_refused_capacity_allocates_nothing();
    test_max_slots_env();
    test_register_name_ignores_grown_ids();
    test_first_version_serves_older_epochs();
    test_first_version_reclaim();
    test_first_version_reclaim_unpinned_control();
    test_display_epoch();
    test_trace_hit_born_epoch();
    test_mapped_images();
    test_slot_size();
    if (g_failed == 0) { printf("test_dispatch: all checks passed\n"); return 0; }
    fprintf(stderr, "test_dispatch: %d check(s) failed\n", g_failed);
    return 1;
}
