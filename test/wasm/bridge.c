/* Host bridge for scripts/test-wasm-islands.sh: lets a test/native program that
 * prints run on wasm32 under Node.  Printing goes to the host, and the
 * capability builtins that `println` references answer "no restriction". */
#include <stdint.h>

typedef struct { int64_t rc; int32_t tag, pad; int64_t length; const char *data; } str;

__attribute__((import_module("test"), import_name("out")))
extern void test_out(const char *data, int32_t len, int32_t newline);

void march_print(void *s) { test_out(((str *)s)->data, (int32_t)((str *)s)->length, 0); }
void march_println(void *s) { test_out(((str *)s)->data, (int32_t)((str *)s)->length, 1); }

int64_t march_cap_check_raw(void *kind, void *target) { (void)kind; (void)target; return 0; }

/* Referenced, never reached once the check above answers 0. */
void *march_cap_cwd(void) { __builtin_trap(); }
void *march_cap_layers(void) { __builtin_trap(); }
void *march_cap_realpath(void *path) { (void)path; __builtin_trap(); }

/* The leak checks in these programs compare two counts. */
int64_t march_live_allocs(void) { return 0; }
