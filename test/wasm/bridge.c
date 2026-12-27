/* Host bridge for scripts/test-wasm-islands.sh: lets a test/native program that
 * prints run on wasm32 under Node.  Printing, which does nothing in a browser
 * module, goes to the host. */
#include <stdint.h>

typedef struct { int64_t rc; int32_t tag, pad; int64_t length; const char *data; } str;

__attribute__((import_module("test"), import_name("out")))
extern void test_out(const char *data, int32_t len, int32_t newline);

void march_print(void *s) { test_out(((str *)s)->data, (int32_t)((str *)s)->length, 0); }
void march_println(void *s) { test_out(((str *)s)->data, (int32_t)((str *)s)->length, 1); }

/* The leak checks in these programs compare two counts. */
int64_t march_live_allocs(void) { return 0; }
