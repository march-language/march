/* The libm functions that Simd operations become, for the browser runtime.
 *
 * fma and fmaf: WebAssembly has no such instruction,
 * and JavaScript's Math no such function, so Simd's fused multiply-add lands
 * here.  The algorithm is musl's src/math/fma.c (Copyright (c) 2005-2020 Rich
 * Felker, et al., MIT license): multiply the 53-bit mantissas exactly, line up
 * the third one, add, and round once. */

typedef struct { uint64_t m; int e, sign; } fma_num;
#define FMA_ZEROINFNAN (0x7ff - 0x3ff - 52 - 1)

static uint64_t fma_bits(double x) { uint64_t u; memcpy(&u, &x, 8); return u; }

static fma_num fma_normalize(double x) {
    uint64_t ix = fma_bits(x);
    int e = (int)(ix >> 52), sign = e & 0x800;
    e &= 0x7ff;
    if (!e) {
        ix = fma_bits(x * 0x1p63);
        e = (int)(ix >> 52) & 0x7ff;
        e = e ? e - 63 : 0x800;
    }
    ix = ((ix & ((1ull << 52) - 1)) | 1ull << 52) << 1;
    return (fma_num){ ix, e - (0x3ff + 52 + 1), sign };
}

/* x * y as a 128-bit number, for x and y below 2^63. */
static void fma_mul(uint64_t *hi, uint64_t *lo, uint64_t x, uint64_t y) {
    uint64_t xl = (uint32_t)x, xh = x >> 32, yl = (uint32_t)y, yh = y >> 32;
    uint64_t t1 = xl * yl, t2 = xl * yh + xh * yl, t3 = xh * yh;
    *lo = t1 + (t2 << 32);
    *hi = t3 + (t2 >> 32) + (t1 > *lo);
}

/* r * 2^e, r a normal double. */
static double fma_scale(double r, int e) {
    if (e > 1023) { r *= 0x1p1023; e -= 1023; if (e > 1023) { r *= 0x1p1023; e -= 1023; if (e > 1023) e = 1023; } }
    else if (e < -1022) {
        r *= 0x1p-1022 * 0x1p53; e += 1022 - 53;
        if (e < -1022) { r *= 0x1p-1022 * 0x1p53; e += 1022 - 53; if (e < -1022) e = -1022; }
    }
    uint64_t u = (uint64_t)(0x3ff + e) << 52;
    double p;
    memcpy(&p, &u, 8);
    return r * p;
}

__attribute__((weak)) double fma(double x, double y, double z) {
    fma_num nx = fma_normalize(x), ny = fma_normalize(y), nz = fma_normalize(z);
    if (nx.e >= FMA_ZEROINFNAN || ny.e >= FMA_ZEROINFNAN) return x * y + z;
    if (nz.e >= FMA_ZEROINFNAN) return nz.e > FMA_ZEROINFNAN ? x * y : z;

    uint64_t rhi, rlo, zhi, zlo;
    fma_mul(&rhi, &rlo, nx.m, ny.m);
    int e = nx.e + ny.e, d = nz.e - e;
    /* A bit shifted out is kept as a sticky last bit. */
    if (d > 0) {
        if (d < 64) { zlo = nz.m << d; zhi = nz.m >> (64 - d); }
        else {
            zlo = 0; zhi = nz.m;
            e = nz.e - 64; d -= 64;
            if (d == 0) { }
            else if (d < 64) {
                rlo = rhi << (64 - d) | rlo >> d | !!(rlo << (64 - d));
                rhi >>= d;
            } else { rlo = 1; rhi = 0; }
        }
    } else {
        zhi = 0; d = -d;
        zlo = d == 0 ? nz.m : d < 64 ? (nz.m >> d | !!(nz.m << (64 - d))) : 1;
    }

    int sign = nx.sign ^ ny.sign, nonzero = 1;
    if (sign == nz.sign) { rlo += zlo; rhi += zhi + (rlo < zlo); }
    else {
        uint64_t t = rlo;
        rlo -= zlo;
        rhi = rhi - zhi - (t < rlo);
        if (rhi >> 63) { rlo = 0 - rlo; rhi = 0 - rhi - !!rlo; sign = !sign; }
        nonzero = !!rhi;
    }

    if (nonzero) {
        e += 64;
        d = __builtin_clzll(rhi) - 1;
        rhi = rhi << d | rlo >> (64 - d) | !!(rlo << d);
    } else if (rlo) {
        d = __builtin_clzll(rlo) - 1;
        rhi = d < 0 ? (rlo >> 1 | (rlo & 1)) : rlo << d;
    } else return x * y + z;   /* exactly zero */
    e -= d;

    int64_t i = (int64_t)rhi;   /* in [2^62, 2^63), last bit sticky */
    if (sign) i = -i;
    double r = (double)i;       /* rounded once, for a normal result */
    if (e < -1022 - 62) {       /* the result is subnormal before rounding */
        if (e == -1022 - 63) {
            double c = sign ? -0x1p63 : 0x1p63;
            if (r == c) return sign ? -0x1p-1022 : 0x1p-1022;   /* rounds up to normal */
            if (rhi << 53) {
                i = (int64_t)(rhi >> 1 | (rhi & 1) | 1ull << 62);
                if (sign) i = -i;
                r = 2 * (double)i - c;
            }
        } else {
            d = 10;             /* leave the rounding to the scaling */
            i = (int64_t)((rhi >> d | !!(rhi << (64 - d))) << d);
            if (sign) i = -i;
            r = (double)i;
        }
    }
    return fma_scale(r, e);
}

/* The product of two floats is exact in a double.  Rounding the sum to odd
 * there makes the second rounding, to float, the only one that counts. */
__attribute__((weak)) float fmaf(float x, float y, float z) {
    double p = (double)x * y, s = p + z;
    double t = s - p, err = (p - (s - t)) + (z - t);
    if (err == err && err != 0 && s - s == 0) {
        uint64_t u = fma_bits(s);
        if (!(u & 1)) {
            u = (err > 0) == (s > 0) ? u + 1 : u - 1;
            memcpy(&s, &u, 8);
        }
    }
    return (float)s;
}

/* The rest of what a vector operation can become: the smaller or larger of two
 * numbers, or the one that is a number. */
__attribute__((weak)) double fmin(double a, double b) { return a != a ? b : b != b || a < b ? a : b; }
__attribute__((weak)) double fmax(double a, double b) { return a != a ? b : b != b || a > b ? a : b; }
__attribute__((weak)) float fminf(float a, float b) { return a != a ? b : b != b || a < b ? a : b; }
__attribute__((weak)) float fmaxf(float a, float b) { return a != a ? b : b != b || a > b ? a : b; }
