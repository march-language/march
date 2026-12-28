/* Ed25519, X25519, ML-KEM-768 and ML-DSA-65 for the browser runtime: the native
 * runtime's own sources (march_nacl.c, march_pqc.c and the vendored code under
 * them), compiled without a C library.
 *
 * Apart from march_runtime_wasm.c because it takes seconds to compile: the
 * driver adds it only to a program that calls one of these functions, with -I
 * on third_party/freestanding.  Every random input is an argument, so nothing
 * here needs the host. */
#include <stdint.h>
#include <stddef.h>

#define MARCH_RUNTIME_WASM

/* What march_nacl.c and march_pqc.c use of march_runtime.h. */
typedef struct { int64_t rc; int32_t tag, pad; int64_t len; char *data; } march_string;
void *march_alloc(int64_t n);
void *march_string_lit(const char *s, int64_t len);

/* As march_runtime_wasm.c keeps it, a string points at its bytes and
 * march_string_lit does not copy them, so a result gets bytes of its own. */
#include <string.h>
static void *wasm_string_copy(const char *s, int64_t len) {
    char *data = march_alloc(len + 8);
    memcpy(data, s, (size_t)len);
    data[len] = '\0';
    return march_string_lit(data, len);
}
#define march_string_lit wasm_string_copy

#include "march_wasm_libc_mem.h"

#include "tweetnacl.c"
#include "march_nacl.c"
#include "pqc.c"
#include "march_pqc.c"
