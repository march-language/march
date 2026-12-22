/* Many readers of ONE key: guards against a catastrophic regression (back
 * to an exclusive table lock).  It does not measure how well the lock
 * scales; see test_vault_distinct_keys_scale.c for that.
 *
 * The stored value is an immediate Int, whose refcount bump is a no-op.
 * With a heap value every reader bumps the SAME refcount, one contended
 * cache line, and once a get stopped allocating its key and reading the
 * clock that bump was most of four threads' time: concurrent reads cost
 * nearly what serialized ones do, so no bound could tell a shared lock from
 * an exclusive one.  With nothing else shared, four readers on a shared lock
 * take about as long as one (~12ms here), and the same reads forced through
 * one mutex take ~10x that (~130ms).
 *
 * The bar is "well clear of serialized": four threads in under half the
 * time of the serialized run, both measured here and now, so load slows
 * both sides alike.  Median-of-N for each phase, so one run landing on a
 * load spike (other sessions benchmarking on this box) can't decide it. */
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <time.h>

extern void *march_vault_new(void *name);
extern void *march_vault_set(void *t, void *k, void *v);
extern void *march_vault_get(void *t, void *k);
extern void *march_vault_ns_set(void *ns, void *k, void *v);
extern void *march_vault_ns_get(void *ns, void *k);
extern void *march_vault_ns_get_found(void *ns, void *k, int64_t *found);
extern void *march_alloc(int64_t);
extern void *march_string_lit(const char *utf8, int64_t len);

#define READS 1000000
#define NSAMPLES 5

static void *g_table;
static void *g_key;

static int64_t now_ms(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void *reader(void *arg) {
    (void)arg;
    for (int i = 0; i < READS; i++) (void)march_vault_get(g_table, g_key);
    return NULL;
}

/* The same reads with every get behind one process-wide mutex: what four
 * readers would cost if Vault's table lock were exclusive. */
static pthread_mutex_t g_serial = PTHREAD_MUTEX_INITIALIZER;
static void *serial_reader(void *arg) {
    (void)arg;
    for (int i = 0; i < READS; i++) {
        pthread_mutex_lock(&g_serial);
        (void)march_vault_get(g_table, g_key);
        pthread_mutex_unlock(&g_serial);
    }
    return NULL;
}

static int64_t run_solo(void) {
    int64_t t0 = now_ms();
    reader(NULL);
    return now_ms() - t0;
}

static int64_t run_four(void *(*fn)(void *)) {
    pthread_t th[4];
    int64_t t0 = now_ms();
    for (int i = 0; i < 4; i++) pthread_create(&th[i], NULL, fn, NULL);
    for (int i = 0; i < 4; i++) pthread_join(th[i], NULL);
    return now_ms() - t0;
}

static int cmp_i64(const void *a, const void *b) {
    int64_t x = *(const int64_t *)a, y = *(const int64_t *)b;
    return (x > y) - (x < y);
}

static int64_t median_of(int64_t *samples, int n) {
    /* n is small (NSAMPLES) — sort in place, samples[] is a scratch copy
     * owned by the caller. */
    qsort(samples, (size_t)n, sizeof(int64_t), cmp_i64);
    return samples[n / 2];
}

static void print_samples(const char *label, int64_t *samples, int n) {
    fprintf(stderr, "%s samples (ms):", label);
    for (int i = 0; i < n; i++) fprintf(stderr, " %lld", (long long)samples[i]);
    fprintf(stderr, "\n");
}

/* The runtime half of the `vault_ns_get` builtin, which no stdlib function
 * calls: a missing namespace, a missing key, a stored word and a stored null
 * (None, or a nullary constructor) are told apart by [found].  Here because
 * this binary links the Vault; test_codegen's "vault_ns_get reader" pins which
 * of the two readers compiled code calls. */
static void check_ns_get(void) {
    void *ns = march_string_lit("ns_get_test", 11);
    void *a = march_string_lit("a", 1), *z = march_string_lit("z", 1);
    void *seven = (void *)(intptr_t)((7 << 1) | 1);
    int64_t found = 9;
    assert(march_vault_ns_get_found(ns, a, &found) == NULL && found == 0);
    assert(march_vault_ns_get(ns, a) == NULL);
    march_vault_ns_set(ns, a, seven);
    found = 9;
    assert(march_vault_ns_get_found(ns, a, &found) == seven && found == 1);
    assert(march_vault_ns_get(ns, a) == seven);
    found = 9;
    assert(march_vault_ns_get_found(ns, z, &found) == NULL && found == 0);
    march_vault_ns_set(ns, z, NULL);
    found = 9;
    assert(march_vault_ns_get_found(ns, z, &found) == NULL && found == 1);
}

int main(void) {
    check_ns_get();
    g_table = march_vault_new(march_string_lit("bench", 5));
    g_key   = march_string_lit("k", 1);
    march_vault_set(g_table, g_key, (void *)(intptr_t)((7 << 1) | 1)); /* immediate Int */

    int64_t solo_samples[NSAMPLES], four_samples[NSAMPLES];
    for (int i = 0; i < NSAMPLES; i++) solo_samples[i] = run_solo();
    for (int i = 0; i < NSAMPLES; i++) four_samples[i] = run_four(reader);

    /* median_of() sorts in place; keep unsorted copies for the failure
     * diagnostic printout below. */
    int64_t solo_sorted[NSAMPLES], four_sorted[NSAMPLES];
    for (int i = 0; i < NSAMPLES; i++) solo_sorted[i] = solo_samples[i];
    for (int i = 0; i < NSAMPLES; i++) four_sorted[i] = four_samples[i];
    int64_t solo_med = median_of(solo_sorted, NSAMPLES);
    int64_t four_med = median_of(four_sorted, NSAMPLES);

    int64_t ser_samples[NSAMPLES];
    for (int i = 0; i < NSAMPLES; i++) ser_samples[i] = run_four(serial_reader);
    int64_t ser_med = median_of(ser_samples, NSAMPLES);
    fprintf(stderr, "solo_median=%lldms four_median=%lldms serialized_median=%lldms\n",
            (long long)solo_med, (long long)four_med, (long long)ser_med);
    /* Guard against a zero-length solo run on a very fast box. */
    if (solo_med < 5) { printf("test_vault_concurrency: skipped (too fast to time)\n"); return 0; }

    int ok = (four_med * 2 < ser_med);
    if (!ok) {
        fprintf(stderr, "test_vault_concurrency: FAILED — four_median (%lldms) "
                "not under half of serialized_median (%lldms)\n",
                (long long)four_med, (long long)ser_med);
        print_samples("solo", solo_samples, NSAMPLES);
        print_samples("four-threads", four_samples, NSAMPLES);
    }
    assert(ok);
    printf("test_vault_concurrency: all passed\n");
    return 0;
}
