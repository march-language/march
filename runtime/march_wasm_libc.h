/* The part of the C library that the shared runtime headers call, for the
 * browser runtime.  A wasm32-unknown-unknown module links no C library, so
 * march_runtime_wasm.c includes this before them.
 *
 * Memory from malloc is an ordinary march_alloc block, and free does nothing:
 * this runtime never gives memory back (the tracing heap reclaims a block that
 * nothing reaches).  With the tracing heap a block is only safe until the next
 * collection, so scratch must not outlive the call that asked for it. */

#include <stdarg.h>

#include "march_wasm_libc_mem.h"

static void *wl_realloc(void *old, size_t used, size_t n) {
    void *p = wl_malloc(n);
    if (used > 0) memcpy(p, old, used);
    return p;
}
static int wl_memcmp(const void *a, const void *b, size_t n) {
    const unsigned char *x = a, *y = b;
    for (; n > 0; n--, x++, y++) if (*x != *y) return *x < *y ? -1 : 1;
    return 0;
}
static size_t wl_strlen(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
static int wl_atoi(const char *s) {
    int neg = *s == '-', n = 0;
    if (*s == '-' || *s == '+') s++;
    for (; *s >= '0' && *s <= '9'; s++) n = n * 10 + (*s - '0');
    return neg ? -n : n;
}

static int wasm_float_g12(char *buf, double f);
static int wasm_float_sci(char *buf, int digits, double f);
static double wasm_strtod(const char *s);

/* The conversions the shared code uses: %s %.*s %c %d %u %x with a zero-padded
 * width, l, ll and z, plus %.12g and %.*e. Anything else traps, so that a new
 * use is noticed at once. */
static int wl_snprintf(char *out, size_t cap, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    size_t len = 0;
#define WL_PUT(c) do { char c_ = (c); if (len + 1 < cap) out[len] = c_; len++; } while (0)
    for (; *fmt; fmt++) {
        if (*fmt != '%') { WL_PUT(*fmt); continue; }
        fmt++;
        int zero = 0, width = 0, prec = -1, wide = 0;
        if (*fmt == '0') { zero = 1; fmt++; }
        while (*fmt >= '0' && *fmt <= '9') width = width * 10 + (*fmt++ - '0');
        if (*fmt == '.') {
            fmt++;
            if (*fmt == '*') { prec = va_arg(ap, int); fmt++; }
            else for (prec = 0; *fmt >= '0' && *fmt <= '9'; fmt++) prec = prec * 10 + (*fmt - '0');
        }
        while (*fmt == 'l' || *fmt == 'z') { if (*fmt == 'l') wide++; fmt++; }
        char tmp[48];
        const char *s = tmp;
        int n = 0;
        switch (*fmt) {
        case '%': tmp[n++] = '%'; break;
        case 'c': tmp[n++] = (char)va_arg(ap, int); break;
        case 's': s = va_arg(ap, const char *);
            if (prec < 0) n = (int)wl_strlen(s);
            else while (n < prec && s[n]) n++;
            break;
        case 'd': case 'u': case 'x': {
            uint64_t v;
            int neg = 0;
            if (*fmt == 'd') {
                int64_t i = wide >= 2 ? va_arg(ap, long long) : va_arg(ap, int);
                neg = i < 0;
                v = neg ? 0 - (uint64_t)i : (uint64_t)i;
            } else v = wide >= 2 ? va_arg(ap, unsigned long long) : va_arg(ap, unsigned);
            unsigned base = *fmt == 'x' ? 16 : 10;
            char rev[24];
            do { rev[n++] = "0123456789abcdef"[v % base]; v /= base; } while (v);
            while (zero && n + neg < width && n < 23) rev[n++] = '0';
            if (neg) rev[n++] = '-';
            for (int i = 0; i < n; i++) tmp[i] = rev[n - 1 - i];
            break;
        }
        case 'g': if (prec != 12) __builtin_trap(); n = wasm_float_g12(tmp, va_arg(ap, double)); break;
        case 'e': n = wasm_float_sci(tmp, prec + 1, va_arg(ap, double)); break;
        default: __builtin_trap();
        }
        for (int i = n; i < width; i++) WL_PUT(' ');
        for (int i = 0; i < n; i++) WL_PUT(s[i]);
    }
#undef WL_PUT
    if (cap > 0) out[len < cap ? len : cap - 1] = '\0';
    va_end(ap);
    return (int)len;
}

/* Nothing reads a browser module's stderr; the exit that follows a message is
 * a trap, as a panic is. */
#define stderr            0
#define fprintf(...)      ((void)0)
#define fputs(s, f)       ((void)0)
#define fputc(c, f)       ((void)0)
#define fwrite(p, z, n, f) ((void)(p))
#define exit(n)           __builtin_trap()
#define abort()           __builtin_trap()

#define memcmp(a, b, n)   wl_memcmp((a), (b), (n))
#define strlen(s)         wl_strlen(s)
#define atoi(s)           wl_atoi(s)
#define strtod(s, e)      wasm_strtod(s)
#define snprintf(...)     wl_snprintf(__VA_ARGS__)
#define getenv(s)         ((char *)0)
#define alloca(n)         __builtin_alloca(n)
#define isnan(f)          __builtin_isnan(f)
#define fabs(f)           __builtin_fabs(f)
#define trunc(f)          __builtin_trunc(f)
#ifndef PRId64
#define PRId64 "lld"
#define PRIx64 "llx"
#endif

/* One thread. */
typedef int pthread_mutex_t, pthread_once_t;
#define PTHREAD_MUTEX_INITIALIZER 0
#define PTHREAD_ONCE_INIT 0
#define pthread_mutex_lock(m)   ((void)(m))
#define pthread_mutex_unlock(m) ((void)(m))
#define pthread_once(o, f)      (*(o) ? 0 : (*(o) = 1, (f)(), 0))
