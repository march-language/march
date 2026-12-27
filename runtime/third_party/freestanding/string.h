/* <string.h> for the vendored code that includes it, in a build with no C
 * library: march_wasm_crypto.c is compiled with -I on this directory.  The
 * functions themselves are march_runtime_wasm.c's. */
#ifndef MARCH_FREESTANDING_STRING_H
#define MARCH_FREESTANDING_STRING_H
#include <stddef.h>
void *memcpy(void *dst, const void *src, size_t n);
void *memmove(void *dst, const void *src, size_t n);
void *memset(void *s, int c, size_t n);
#endif
