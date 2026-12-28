/* malloc for shared runtime code in the browser runtime: see march_wasm_libc.h. */

/* march_alloc sets the first word to one, a reference count. */
static void *wl_malloc(size_t n) {
    if (n > SIZE_MAX - 16) __builtin_trap();
    char *p = march_alloc((int64_t)(n < 8 ? 8 : n));
    *(int64_t *)p = 0;
    return p;
}
#define malloc(n)         wl_malloc(n)
#define calloc(n, z)      wl_malloc((size_t)(n) * (size_t)(z))
#define free(p)           ((void)(p))
