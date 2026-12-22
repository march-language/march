/* test_fn_table.c: the function tables a compiled program registers
 * (march_fn_table_register) and the PC lookup a crash report does over them.
 *
 * A program built as several LLVM units registers one table per unit, each
 * with its own text bounds.  The runtime only compares addresses, so the
 * "text" here is a byte buffer and the "functions" are offsets into it.
 *
 * Registration is process-global and append-only, so every scenario runs in
 * its own forked child.
 */
#include "march_runtime.h"

#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

/* The layout llvm_toplevel.ml's fn_table_block emits: { ptr, ptr, i64, ptr }. */
typedef struct {
    const char *name;
    const char *file;
    int64_t     line;
    void       *fn;
} fn_info;

static char text[8192];
#define AT(off) ((void *)(text + (off)))

/* Unit A: [100, 400).  Definition order is not address order. */
static const fn_info table_a[] = {
    { "a_mid",  "a.march", 20, AT(200) },
    { "a_last", "a.march", 30, AT(300) },
    { "a_first","a.march", 10, AT(100) },
};
static const int64_t len_a = 3;
#define END_A AT(400)

/* Unit B: [1000, 1200), above a gap. */
static const fn_info table_b[] = {
    { "b_second", "b.march", 7, AT(1100) },
    { "b_first",  "b.march", 3, AT(1000) },
};
static const int64_t len_b = 2;
#define END_B AT(1200)

/* Unit C: [2000, 2050), one function; registered late in one scenario. */
static const fn_info table_c[] = {
    { "c_only", "c.march", 1, AT(2000) },
};
static const int64_t len_c = 1;
#define END_C AT(2050)

/* A unit whose end marker is not above its last function: unusable. */
static const fn_info table_bad[] = {
    { "bad_lo", "bad.march", 1, AT(3000) },
    { "bad_hi", "bad.march", 2, AT(3100) },
};
static const int64_t len_bad = 2;
#define END_BAD AT(3100)

static int failures = 0;

static void expect_hit(int off, const char *name, const char *file, int64_t line) {
    const char *n = NULL, *f = NULL;
    int64_t l = -1;
    if (!march_fn_table_resolve(AT(off), &n, &f, &l)) {
        fprintf(stderr, "  FAIL: pc +%d: expected %s, got no entry\n", off, name);
        failures++;
        return;
    }
    if (strcmp(n, name) != 0 || strcmp(f, file) != 0 || l != line) {
        fprintf(stderr, "  FAIL: pc +%d: expected %s (%s:%lld), got %s (%s:%lld)\n",
                off, name, file, (long long)line, n, f, (long long)l);
        failures++;
    }
}

static void expect_miss(int off) {
    const char *n = NULL;
    if (march_fn_table_resolve(AT(off), &n, NULL, NULL)) {
        fprintf(stderr, "  FAIL: pc +%d: expected no entry, got %s\n", off, n);
        failures++;
    }
}

static void check_a(void) {
    expect_miss(0);
    expect_miss(99);
    expect_hit(100, "a_first", "a.march", 10);
    expect_hit(199, "a_first", "a.march", 10);
    expect_hit(200, "a_mid",   "a.march", 20);
    expect_hit(250, "a_mid",   "a.march", 20);
    expect_hit(300, "a_last",  "a.march", 30);
    expect_hit(399, "a_last",  "a.march", 30);
    expect_miss(400);                       /* exclusive end bound */
}

static void check_b(void) {
    expect_miss(999);
    expect_hit(1000, "b_first",  "b.march", 3);
    expect_hit(1099, "b_first",  "b.march", 3);
    expect_hit(1100, "b_second", "b.march", 7);
    expect_hit(1199, "b_second", "b.march", 7);
    expect_miss(1200);                      /* exclusive end bound */
    expect_miss(5000);
}

/* One table: the answers a single-unit program gets today. */
static int scenario_single(void) {
    march_fn_table_register(table_a, &len_a, END_A);
    for (int i = 0; i < 3; i++) check_a();
    expect_miss(700);
    expect_miss(1000);                      /* B was never registered */
    return failures;
}

/* No table at all: nothing resolves. */
static int scenario_none(void) {
    expect_miss(100);
    expect_miss(1000);
    return failures;
}

/* Two tables: a PC resolves in the table whose bounds contain it. */
static int scenario_two(void) {
    march_fn_table_register(table_a, &len_a, END_A);
    march_fn_table_register(table_b, &len_b, END_B);
    for (int i = 0; i < 3; i++) {
        check_a();
        expect_miss(401);                   /* the gap between the two */
        expect_miss(700);
        check_b();
    }
    return failures;
}

/* The same, registered in descending address order. */
static int scenario_two_reversed(void) {
    march_fn_table_register(table_b, &len_b, END_B);
    march_fn_table_register(table_a, &len_a, END_A);
    for (int i = 0; i < 3; i++) { check_b(); expect_miss(700); check_a(); }
    return failures;
}

/* A table registered after the first lookup is found by the next one. */
static int scenario_late(void) {
    march_fn_table_register(table_a, &len_a, END_A);
    check_a();
    expect_miss(2000);
    march_fn_table_register(table_c, &len_c, END_C);
    expect_hit(2000, "c_only", "c.march", 1);
    expect_hit(2049, "c_only", "c.march", 1);
    expect_miss(2050);
    check_a();
    march_fn_table_register(table_b, &len_b, END_B);
    check_b();
    check_a();
    expect_hit(2010, "c_only", "c.march", 1);
    return failures;
}

/* A table whose end marker is not above its last function is skipped; the
 * others still resolve. */
static int scenario_bad_table(void) {
    march_fn_table_register(table_bad, &len_bad, END_BAD);
    march_fn_table_register(table_a, &len_a, END_A);
    check_a();
    expect_miss(3000);
    expect_miss(3050);
    expect_miss(3100);
    return failures;
}

/* An empty table and a NULL length register nothing and break nothing. */
static int scenario_empty(void) {
    static const int64_t zero = 0;
    march_fn_table_register(table_c, &zero, END_C);
    march_fn_table_register(table_b, NULL, END_B);
    march_fn_table_register(table_a, &len_a, END_A);
    check_a();
    expect_miss(2000);
    expect_miss(1000);
    return failures;
}

/* The same table registered twice is one table. */
static int scenario_twice(void) {
    march_fn_table_register(table_a, &len_a, END_A);
    march_fn_table_register(table_a, &len_a, END_A);
    check_a();
    return failures;
}

/* The first lookups race from several threads: each table is indexed once
 * and every thread sees the same answers. */
static void *lookup_worker(void *arg) {
    (void)arg;
    intptr_t bad = 0;
    for (int i = 0; i < 2000; i++) {
        const char *n = NULL;
        if (!march_fn_table_resolve(AT(250), &n, NULL, NULL) || strcmp(n, "a_mid") != 0) bad++;
        if (!march_fn_table_resolve(AT(1150), &n, NULL, NULL) || strcmp(n, "b_second") != 0) bad++;
        if (march_fn_table_resolve(AT(700), &n, NULL, NULL)) bad++;
        if (march_fn_table_resolve(AT(400), &n, NULL, NULL)) bad++;
    }
    return (void *)bad;
}

static int scenario_threads(void) {
    march_fn_table_register(table_a, &len_a, END_A);
    march_fn_table_register(table_b, &len_b, END_B);
    pthread_t th[8];
    for (int i = 0; i < 8; i++) pthread_create(&th[i], NULL, lookup_worker, NULL);
    for (int i = 0; i < 8; i++) {
        void *r = NULL;
        pthread_join(th[i], &r);
        if ((intptr_t)r != 0) {
            fprintf(stderr, "  FAIL: thread %d saw %ld wrong answers\n", i, (long)(intptr_t)r);
            failures++;
        }
    }
    return failures;
}

/* Lookups run while another thread registers: a reader sees a table whole
 * or not at all. */
static void *late_reader(void *arg) {
    (void)arg;
    intptr_t bad = 0;
    for (int i = 0; i < 20000; i++) {
        const char *n = NULL;
        if (!march_fn_table_resolve(AT(250), &n, NULL, NULL) || strcmp(n, "a_mid") != 0) bad++;
        if (march_fn_table_resolve(AT(1150), &n, NULL, NULL) && strcmp(n, "b_second") != 0) bad++;
        if (march_fn_table_resolve(AT(2010), &n, NULL, NULL) && strcmp(n, "c_only") != 0) bad++;
        if (march_fn_table_resolve(AT(700), &n, NULL, NULL)) bad++;
    }
    return (void *)bad;
}

static int scenario_register_while_reading(void) {
    march_fn_table_register(table_a, &len_a, END_A);
    pthread_t th[4];
    for (int i = 0; i < 4; i++) pthread_create(&th[i], NULL, late_reader, NULL);
    march_fn_table_register(table_b, &len_b, END_B);
    march_fn_table_register(table_c, &len_c, END_C);
    for (int i = 0; i < 4; i++) {
        void *r = NULL;
        pthread_join(th[i], &r);
        if ((intptr_t)r != 0) {
            fprintf(stderr, "  FAIL: reader %d saw %ld wrong answers\n", i, (long)(intptr_t)r);
            failures++;
        }
    }
    check_a();
    check_b();
    expect_hit(2010, "c_only", "c.march", 1);
    return failures;
}

static int run(const char *name, int (*scenario)(void)) {
    fflush(NULL);
    pid_t pid = fork();
    if (pid < 0) { perror("fork"); return 1; }
    if (pid == 0) _exit(scenario() ? 1 : 0);
    int status = 0;
    if (waitpid(pid, &status, 0) < 0) { perror("waitpid"); return 1; }
    int ok = WIFEXITED(status) && WEXITSTATUS(status) == 0;
    printf("%s %s\n", ok ? "ok  " : "FAIL", name);
    return ok ? 0 : 1;
}

int main(void) {
    int bad = 0;
    bad += run("no table", scenario_none);
    bad += run("single table", scenario_single);
    bad += run("two tables", scenario_two);
    bad += run("two tables, registered high to low", scenario_two_reversed);
    bad += run("table registered after the first lookup", scenario_late);
    bad += run("unusable table is skipped", scenario_bad_table);
    bad += run("empty and NULL-length tables", scenario_empty);
    bad += run("same table registered twice", scenario_twice);
    bad += run("first lookups from eight threads", scenario_threads);
    bad += run("registration during lookups", scenario_register_while_reading);
    if (bad) { printf("test_fn_table: %d scenario(s) FAILED\n", bad); return 1; }
    printf("test_fn_table: all scenarios passed\n");
    return 0;
}
