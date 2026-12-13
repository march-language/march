/* This is what Task 1's striped reader-count lock (vault_rwlock_t in
 * runtime/march_extras.c) actually governs: four threads reading DISTINCT
 * keys (and therefore distinct values — no shared refcount) from the same
 * table should scale close to 1x, because each reader hashes to its own
 * cache-line-isolated stripe and no two readers RMW the same word.
 *
 * Contrast with test_vault_concurrency.c, which has all four threads read
 * the SAME key and is dominated by march_incrc contention on that key's one
 * shared value — a real cost, but not a table-lock cost, and not what this
 * test measures. This test's tight bound is only possible because that
 * confound is removed: each thread's value object is distinct, so no
 * refcount field is shared across threads.
 *
 * THIS TEST RUNS ON ITS OWN `vault-scale` ALIAS, NOT `runtest` — see the
 * comment in test/dune for why (it's a parallel-scaling benchmark, sensitive
 * to core availability, and this repo's dev boxes routinely run several
 * other sessions' compiles/benchmarks concurrently). Run it deliberately
 * with `dune build @vault-scale`, ideally on an otherwise-quiet box. A
 * failure here on a loaded box is expected and is not, by itself, evidence
 * of a regression — re-run on a quiet one before concluding anything.
 *
 * READS=1,000,000 (not 200,000): at 200K, solo runs at ~9ms — close enough
 * to the 1ms wall-clock quantization that the four/solo ratio flaked ~25%
 * of the time (observed 1.7x-3.6x across 20 runs at the 3x bound, same
 * quantization problem test_vault_concurrency.c hit at 200K). 1M reads
 * tightened it, but even then a single (solo, four-thread) sample pair
 * flaked 2/40 runs across two 20-run batches, both times at just over 3x and
 * both coinciding with `uptime` load averages of ~19-20 on this 14-core box.
 * Root cause was a load spike landing on a single sample, not the lock; see
 * ROUND 3 below.
 *
 * ROUND 3 — median-of-N, not a single sample: both phases now run N=5 times
 * and the assertion compares MEDIANS. A median is immune to any one run (in
 * either phase) landing during a load spike, without loosening the bound —
 * loosening would hide a real regression exactly as easily as it hides a
 * load spike. This closed most of the gap: 20/20 same-key runs, but the
 * distinct-key test still hit 1/20 (four-median 133ms vs. solo-median 43ms
 * — 3.09x), with all five four-thread samples that run elevated TOGETHER
 * (125-142ms) against a rock-flat solo (42-44ms). A within-run median can't
 * fix a whole-run contention window — that's core availability during the
 * parallel phase, not tail latency in the lock. Confirmed by cross-run
 * pattern: the very next run also spiked (134ms, 2.98x, just passed), i.e.
 * two runs seconds apart both elevated — consistent with a real host
 * contention window, not per-run randomness in the lock itself.
 *
 * ROUND 4 — moved to its own alias instead of chasing the bound further: a
 * parallel-scaling assertion is a benchmark, not a unit test (same
 * reasoning as this repo's `types-check`/`grammar-check`/
 * `stdlib-march-properties` own-alias precedents in test/dune), so it no
 * longer needs to be green under arbitrary host load on every PR.
 *
 * Measured figures, this repo's 14-core dev box, box under concurrent load
 * from other sessions throughout (see "bench load contamination" in project
 * memory) — kept here so the next reader doesn't have to re-derive them:
 *   - original exclusive pthread_mutex_t:                ~9.5x
 *   - pthread_rwlock_t (rejected — Darwin pathology, see march_extras.c): ~18x
 *   - single hand-rolled atomic reader count (round 1):    5.6x-7.0x
 *   - striped reader counters, SAME key (test_vault_concurrency.c):
 *     5.7x-6.5x — refcount-bound, not lock-bound, see that file
 *   - striped reader counters, DISTINCT keys (this test): median ~2.0x,
 *     with a 63-134ms four-thread wall-time spread across 20 runs under
 *     host load (solo held flat at 42-45ms) — this is what the striped
 *     lock actually buys over a single counter. A single shared counter
 *     cannot reach this regardless of implementation quality: every reader
 *     RMWs the same cache line, which is exactly the bottleneck striping
 *     removes.
 *
 * ROUND 5 — hard-coded 4 threads broke on hosted CI: this test moved onto
 * the `conformance` job's CI legs (ubuntu-24.04, macos-15), which run on
 * 2-4 core hosted runners. The original reasoning for putting a
 * parallel-scaling assertion in CI at all ("runners are quiet") was simply
 * wrong — quiet isn't the constraint, available cores is. With 4 reader
 * threads competing for 2-4 cores, even the striped lock can't show
 * anything close to 1-2x, because the OS is time-slicing threads onto a
 * core count at or below the thread count; that's indistinguishable from
 * lock contention in the wall-clock signal.
 *
 * Fix: read the actual core count at runtime (sysconf(_SC_NPROCESSORS_ONLN))
 * and adapt both the thread count T = min(4, ncores) and the pass/fail bound
 * to it, instead of assuming a fixed 4-thread shape. The bound is
 * `four_median < solo_median * (T * 0.9)`: with T threads on at least T
 * cores, the striped lock should stay near its measured 1-2x regardless of
 * T, while an exclusive lock costs close to Tx (contention scales with
 * thread count, not core count, once T <= ncores). Multiplying by 0.9
 * keeps daylight between the two: at T=2 the bound is 1.8 (striped's
 * ~1.0-1.5x passes comfortably, exclusive's ~2.0x fails); at T=4 it is 3.6
 * (striped's ~2.0x passes, exclusive's ~9.5x fails by a wide margin). So
 * the test keeps its discriminating power at every machine size — 2-core
 * hosted CI runners included — instead of only on a big dev box. Below 2
 * cores a scaling assertion is meaningless (there's no room for the
 * "distinct" part of the test to show anything), so the test skips
 * outright rather than asserting anything.
 *
 * ROUND 6 (2026-12-13) — per-thread CPU time, not wall time.  Rounds 3-5
 * fought one confound: a wall clock cannot tell a reader waiting on a LOCK
 * from a reader waiting for a CORE.  The 3-core macOS CI runner kept
 * measuring 3.2x-3.5x at T=3 (bound 2.7) on PRs that touched no runtime
 * code: worse than full serialisation, so that was the runner's load, not
 * the lock.  Each reader now times its own CLOCK_THREAD_CPUTIME_ID.  A
 * descheduled thread accumulates no CPU time, so load drops out; the
 * regressions this test guards still cost CPU, because a shared reader word
 * bounces one cache line between cores on every read and a contended mutex
 * traps into the kernel.
 *
 * The figure asserted is the FASTEST reader's CPU time in a parallel run
 * (median over the runs) against the median solo CPU time.  Readers pick
 * one of VAULT_RD_STRIPES = 16 stripes by hashing pthread_self(), so about a
 * third of 4-thread runs put two readers on one stripe, and those two bounce
 * its cache line exactly as the regression does: a MEAN over the threads
 * reached 2.96x on the real lock.  The regressions slow EVERY reader; a
 * stripe collision slows only the readers that share one.  The fastest
 * reader fails only when no reader has a stripe of its own (about 1% of
 * layouts).
 *
 * T is now always 4, whatever the core count (2+): CPU time does not care
 * that 4 threads share 3 cores, and at T=2 a mutex regression cannot be
 * told from the real lock at all.  Measured on the 14-core dev box, using
 * the -DVAULT_SCALE_SIM_* builds below as the regressions:
 *   - real striped lock, fastest reader, 60 runs:   0.96x-2.42x
 *   - one shared reader word:   7.5x-9.2x quiet, 5.1x-8.8x under 28 busy loops
 *   - one exclusive mutex:      8.3x-9.6x quiet, 8.6x-8.7x under 28 busy loops
 * while the wall ratio of the real lock moved 1.2x -> 3.4x with load alone.
 * BOUND = 4.0 sits between the two. */
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

extern void *march_vault_new(void *name);
extern void *march_vault_set(void *t, void *k, void *v);
extern void *march_vault_get(void *t, void *k);
extern void *march_alloc(int64_t);
extern void *march_string_lit(const char *utf8, int64_t len);

#define READS 1000000
#define MAX_THREADS 4
#define NSAMPLES 5

#define BOUND 4.0 /* fastest reader's CPU / solo CPU; see ROUND 6 */

static int g_nthreads; /* T = MAX_THREADS on any 2+ core box; see ROUND 6 */

static void *g_table;
static void *g_keys[MAX_THREADS];

/* Simulated regressions, for proving the assertion still fails on what it
 * guards (ROUND 6): build with -DVAULT_SCALE_SIM_SHARED_WORD (every reader
 * RMWs one shared word, like round 1's single atomic reader count) or
 * -DVAULT_SCALE_SIM_MUTEX (every read takes one exclusive mutex, like the
 * original table lock).  Neither is defined in the dune rule. */
#if defined(VAULT_SCALE_SIM_SHARED_WORD)
#include <stdatomic.h>
static _Atomic long g_sim_word;
#elif defined(VAULT_SCALE_SIM_MUTEX)
static pthread_mutex_t g_sim_mu = PTHREAD_MUTEX_INITIALIZER;
#endif

static inline void get_one(void *key) {
#if defined(VAULT_SCALE_SIM_SHARED_WORD)
    atomic_fetch_add(&g_sim_word, 1);
    (void)march_vault_get(g_table, key);
    atomic_fetch_sub(&g_sim_word, 1);
#elif defined(VAULT_SCALE_SIM_MUTEX)
    pthread_mutex_lock(&g_sim_mu);
    (void)march_vault_get(g_table, key);
    pthread_mutex_unlock(&g_sim_mu);
#else
    (void)march_vault_get(g_table, key);
#endif
}

static int64_t now_us(clockid_t clk) {
    struct timespec ts; clock_gettime(clk, &ts);
    return (int64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

struct reader_arg { int idx; int64_t cpu_us; };

/* Each reader times ITS OWN CPU time (CLOCK_THREAD_CPUTIME_ID), not the
 * wall clock: see ROUND 6 in the header. */
static void *reader(void *arg) {
    struct reader_arg *a = arg;
    int64_t c0 = now_us(CLOCK_THREAD_CPUTIME_ID);
    for (int i = 0; i < READS; i++) get_one(g_keys[a->idx]);
    a->cpu_us = now_us(CLOCK_THREAD_CPUTIME_ID) - c0;
    return NULL;
}

/* One solo run: the CPU time of READS reads with no other reader. */
static int64_t run_solo(void) {
    struct reader_arg a = { 0, 0 };
    reader(&a);
    return a.cpu_us;
}

/* One parallel run: T readers on distinct keys at once.  Returns the
 * FASTEST reader's CPU time (each thread did READS reads, as solo did; see
 * ROUND 6 for why the fastest), and the run's wall time through *wall_us
 * for the diagnostic line only. */
static int64_t run_parallel_threads(int64_t *wall_us) {
    pthread_t th[MAX_THREADS];
    struct reader_arg args[MAX_THREADS];
    int64_t w0 = now_us(CLOCK_MONOTONIC);
    for (int i = 0; i < g_nthreads; i++) {
        args[i].idx = i; args[i].cpu_us = 0;
        pthread_create(&th[i], NULL, reader, &args[i]);
    }
    for (int i = 0; i < g_nthreads; i++) pthread_join(th[i], NULL);
    *wall_us = now_us(CLOCK_MONOTONIC) - w0;
    int64_t min = args[0].cpu_us;
    for (int i = 1; i < g_nthreads; i++)
        if (args[i].cpu_us < min) min = args[i].cpu_us;
    return min;
}

static int cmp_i64(const void *a, const void *b) {
    int64_t x = *(const int64_t *)a, y = *(const int64_t *)b;
    return (x > y) - (x < y);
}

static int64_t median_of(int64_t *samples, int n) {
    qsort(samples, (size_t)n, sizeof(int64_t), cmp_i64);
    return samples[n / 2];
}

static void print_samples(const char *label, int64_t *samples, int n) {
    fprintf(stderr, "%s samples (us):", label);
    for (int i = 0; i < n; i++) fprintf(stderr, " %lld", (long long)samples[i]);
    fprintf(stderr, "\n");
}

int main(void) {
    long ncores = sysconf(_SC_NPROCESSORS_ONLN);
    if (ncores < 2) {
        printf("test_vault_distinct_keys_scale: skipped (ncores=%ld < 2 — a "
                "parallel-scaling assertion is meaningless on one core)\n",
                ncores);
        return 0;
    }
    g_nthreads = MAX_THREADS;
    double bound = BOUND;

    g_table = march_vault_new(march_string_lit("bench-distinct", 14));
    char buf[16];
    for (int i = 0; i < g_nthreads; i++) {
        int len = snprintf(buf, sizeof buf, "k%d", i);
        g_keys[i] = march_string_lit(buf, (int64_t)len);
        march_vault_set(g_table, g_keys[i], march_string_lit("v", 1));
    }

    int64_t solo_samples[NSAMPLES], par_samples[NSAMPLES], wall_samples[NSAMPLES];
    for (int i = 0; i < NSAMPLES; i++) solo_samples[i] = run_solo();
    for (int i = 0; i < NSAMPLES; i++) par_samples[i] = run_parallel_threads(&wall_samples[i]);

    /* median_of() sorts in place; keep unsorted copies for the failure
     * diagnostic printout below. */
    int64_t solo_sorted[NSAMPLES], par_sorted[NSAMPLES], wall_sorted[NSAMPLES];
    for (int i = 0; i < NSAMPLES; i++) solo_sorted[i] = solo_samples[i];
    for (int i = 0; i < NSAMPLES; i++) par_sorted[i] = par_samples[i];
    for (int i = 0; i < NSAMPLES; i++) wall_sorted[i] = wall_samples[i];
    int64_t solo_med = median_of(solo_sorted, NSAMPLES);
    int64_t par_med = median_of(par_sorted, NSAMPLES);
    int64_t wall_med = median_of(wall_sorted, NSAMPLES);

    double ratio = solo_med > 0 ? (double)par_med / (double)solo_med : 0.0;
    fprintf(stderr, "ncores=%ld T=%d bound=%.2f solo_cpu_median=%lldus "
            "fastest_thread_cpu_median=%lldus cpu_ratio=%.2f (wall, not asserted: "
            "parallel_median=%lldus wall_ratio=%.2f)\n",
            ncores, g_nthreads, bound, (long long)solo_med, (long long)par_med,
            ratio, (long long)wall_med,
            solo_med > 0 ? (double)wall_med / (double)solo_med : 0.0);
    /* Guard against a zero-length solo run on a very fast box. */
    if (solo_med < 5000) { printf("test_vault_distinct_keys_scale: skipped (too fast to time)\n"); return 0; }

    int ok = ratio < bound;
    if (!ok) {
        fprintf(stderr, "test_vault_distinct_keys_scale: FAILED — fastest reader's CPU "
                "median (%lldus) not < solo CPU median (%lldus) * %.2f (T=%d, ncores=%ld)\n",
                (long long)par_med, (long long)solo_med, bound, g_nthreads, ncores);
        print_samples("solo cpu", solo_samples, NSAMPLES);
        print_samples("fastest-thread cpu", par_samples, NSAMPLES);
    }
    assert(ok);
    printf("test_vault_distinct_keys_scale: all passed\n");
    return 0;
}
