/* Loads the library run.sh built from calc.march.  Exits 0 when every call
   answers as calc.march says. */
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

typedef struct { int64_t rc; int32_t tag, pad; int64_t len; char data[]; } str;
static str *(*mk)(const char *, int64_t);
static void (*rel)(void *);
static int (*add)(int64_t, int64_t, int64_t *, str **);
static int (*half)(double, double *, str **);
static int (*is_big)(int64_t, double, int64_t *, str **);
static int (*size)(str *, int64_t *, str **);
static int (*same)(str *, str **, str **);
static int (*join)(str *, str *, str **, str **);
static int (*second)(str *, str *, str **, str **);
static int (*constant)(str **, str **);
static int (*hello)(str *, str **);
static int (*nothing)(str *, str **);
static int (*total)(int64_t, str *, int64_t *, str **);
static int (*checked)(int64_t, str *, str **, str **);
static int (*give_up)(str *, str **);
static int (*spawns)(int64_t, int64_t *, str **);

static int bad;
#define CHECK(c) do { if (!(c)) { printf("FAILED line %d: %s\n", __LINE__, #c); bad = 1; } } while (0)
static int is(str *s, const char *want) {
    int ok = s && (size_t)s->len == strlen(want) && !memcmp(s->data, want, strlen(want));
    if (!ok) printf("got %.*s\n", s ? (int)s->len : 4, s ? s->data : "NULL");
    return ok;
}

static void *round_trip(void *arg) {
    long n = (long)arg;
    for (long i = 0; i < n; i++) {
        str *a = mk("left", 4), *b = mk("right", 5), *r = NULL, *e = NULL;
        int64_t k = 0;
        CHECK(!join(a, b, &r, &e) && is(r, "left-right-left")); rel(r);
        CHECK(!same(a, &r, &e) && r == a); rel(r);
        CHECK(!second(a, b, &r, &e) && r == b); rel(r);
        CHECK(!nothing(a, &e));
        CHECK(!total(10, a, &k, &e) && k == 201);
        CHECK(checked(0, a, &r, &e) == 1 && is(e, "division by zero")); rel(e);
        CHECK(!checked(4, a, &r, &e) && is(r, "item left,item left,item left25")); rel(r);
        CHECK(give_up(b, NULL) == 1);
        /* The caller still owns both, whatever the calls did with them. */
        CHECK(a->rc == 1 && b->rc == 1 && is(a, "left") && is(b, "right"));
        rel(a); rel(b);
        if (bad) return NULL;
    }
    return NULL;
}

static long rss_kb(void) {
    long n = 0, r = 0;
    FILE *f = fopen("/proc/self/statm", "r");
    if (!f) return 0; /* macOS: no leak check */
    if (fscanf(f, "%ld %ld", &n, &r) != 2) r = 0;
    fclose(f);
    return r * (sysconf(_SC_PAGESIZE) / 1024);
}

#define GET(f) (*(void **)&f = dlsym(lib, "Calc_" #f)); CHECK(f)
int main(int argc, char **argv) {
    if (argc != 2) return 2;
    setvbuf(stdout, NULL, _IONBF, 0);
    void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (!lib) { printf("%s\n", dlerror()); return 1; }
    *(void **)&mk = dlsym(lib, "march_string_lit");
    *(void **)&rel = dlsym(lib, "march_decrc");
    *(void **)&add = dlsym(lib, "plus");
    GET(half); GET(is_big); GET(size); GET(same); GET(join); GET(second);
    GET(constant); GET(hello); GET(nothing); GET(total); GET(checked); GET(give_up); GET(spawns);
    CHECK(mk && rel && add);
    CHECK(!dlsym(lib, "march_alloc") && !dlsym(lib, "march_main") && !dlsym(lib, "main"));
    if (bad) return 1;

    str *r = NULL, *e = NULL, *w = mk("world", 5);
    int64_t n = 0;
    double d = 0;
    CHECK(!add(2, -44, &n, &e) && n == -42);
    CHECK(!half(5.0, &d, &e) && d == 2.5);
    CHECK(!is_big(3, 2.5, &n, &e) && n == 1);
    CHECK(!is_big(2, 2.5, &n, &e) && n == 0);
    CHECK(!size(w, &n, &e) && n == 5);
    CHECK(!constant(&r, &e) && is(r, "always"));
    CHECK(!hello(w, &e));
    CHECK(add(INT64_MAX / 2, INT64_MAX / 2, &n, &e) == 1 && is(e, "attempt to add with overflow"));
    if (e) rel(e);
    e = NULL;
    CHECK(!spawns(41, &n, &e) && n == 42);

    /* The first rounds fill the allocator. */
    round_trip((void *)2000);
    long before = rss_kb();
    round_trip((void *)60000);
    long grown = rss_kb() - before;
    if (grown > 2000) { printf("FAILED: %ld KB more after 60000 rounds\n", grown); bad = 1; }

    pthread_t t[4];
    for (int i = 0; i < 4; i++) pthread_create(&t[i], NULL, round_trip, (void *)2000);
    for (int i = 0; i < 4; i++) pthread_join(t[i], NULL);

    pid_t pid = fork();
    if (!pid) { round_trip((void *)100); _exit(bad); }
    int st = 1;
    waitpid(pid, &st, 0);
    CHECK(st == 0);
    if (!bad) printf("ok\n");
    return bad;
}
