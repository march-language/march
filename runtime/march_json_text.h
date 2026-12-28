/* JSON text: string literals, numbers (the shortest digits that read back) and
 * whole JsonValues.
 *
 * Included once by each runtime: march_runtime.c or march_extras.c (native) and
 * march_runtime_wasm.c.  Not a header to include anywhere else.  What differs
 * between the two (the width of a slot, scratch memory) goes through the MR_
 * macros of march_portable.h; the C library calls used here are the ones
 * march_runtime_wasm.c supplies itself, since a browser module links none. */

/* json_quote_string(s): the JSON string literal for s -- '"', s with the
 * escapes below, '"' -- in one counted allocation.  Json.to_string used to do
 * this in March, two calls per byte (string_byte_at + escape_of) and a
 * concat for the quotes: about 15% of the CPU of a 100-object response.
 *
 * Writes exactly what stdlib Json's escape_of did, and what the interpreter
 * (eval_builtins.ml) and JS (march_runtime.mjs) versions write: \" \\ \n \r
 * \t \b \f, any other byte below 0x20 as \u00XX in lowercase hex, every
 * other byte (0x7f, UTF-8) as is.  json_esc_len[c] is the escape's length,
 * 0 for a byte copied as is. */
static const uint8_t json_esc_len[256] = {
    6,6,6,6,6,6,6,6,2,2,2,6,2,2,6,6, 6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,
    0,0,2,0,0,0,0,0,0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
    0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,0,0,0,0,2,0,0,0,
};

void *march_json_quote_string(void *s) {
    march_string *ss = (march_string *)s;
    const unsigned char *src = (const unsigned char *)ss->data;
    int64_t n = ss->len, extra = 0;
    for (int64_t i = 0; i < n; i++) {
        uint8_t e = json_esc_len[src[i]];
        if (e) extra += e - 1;
    }
    march_string *r = march_string_alloc(n + extra + 2);
    char *out = r->data;
    *out++ = '"';
    if (extra == 0) {
        memcpy(out, src, (size_t)n);
        out += n;
    } else {
        static const char hex[] = "0123456789abcdef";
        int64_t run = 0;   /* start of the bytes not yet copied */
        for (int64_t i = 0; i < n; i++) {
            unsigned char c = src[i];
            if (!json_esc_len[c]) continue;
            memcpy(out, src + run, (size_t)(i - run));
            out += i - run;
            run = i + 1;
            *out++ = '\\';
            switch (c) {
            case '"':  *out++ = '"';  break;
            case '\\': *out++ = '\\'; break;
            case '\n': *out++ = 'n';  break;
            case '\r': *out++ = 'r';  break;
            case '\t': *out++ = 't';  break;
            case '\b': *out++ = 'b';  break;
            case '\f': *out++ = 'f';  break;
            default:
                *out++ = 'u'; *out++ = '0'; *out++ = '0';
                *out++ = hex[c >> 4]; *out++ = hex[c & 15];
                break;
            }
        }
        memcpy(out, src + run, (size_t)(n - run));
        out += n - run;
    }
    *out++ = '"';
    *out = '\0';
    str_stats_copied(n + 2);
    return r;
}

/* ── Shortest round-trip double formatting (JSON numbers) ────────────────────
 *
 * march_format_double_js(buf, v) writes the text JavaScript's
 * Number.prototype.toString (and so JSON.stringify) writes for a finite v:
 * the SHORTEST decimal that reads back as exactly v, closest to v when
 * several are that short, laid out by the ECMAScript rules (digits up to
 * 1e21, "0.000001" down to 1e-6, "1e-7" / "1.5e+21" beyond).
 *
 * The digits come from Schubfach (R. Giulietti, "The Schubfach way to render
 * doubles", 2020; the algorithm behind Java 19's Double.toString): one
 * 128-bit multiply by a precomputed power of ten for each of the value and
 * the two ends of its rounding interval, then a choice between at most four
 * candidates.  schubfach_g[k - K_MIN] = floor(10^-k / 2^r) + 1 scaled into
 * [2^125, 2^126), split into 63-bit halves; it was generated with exact
 * rational arithmetic by scripts/gen_schubfach_table.py. */

#include "march_schubfach_table.h"

static inline int64_t sf_flog10pow2(int64_t q) { return (q * 661971961083LL) >> 41; }
static inline int64_t sf_flog10threequarterspow2(int64_t q) {
    return (q * 661971961083LL - 274743187321LL) >> 41;
}
static inline int64_t sf_flog2pow10(int64_t e) { return (e * 913124641741LL) >> 38; }

static inline uint64_t sf_rop(uint64_t g1, uint64_t g0, uint64_t cp) {
    const uint64_t MASK63 = 0x7fffffffffffffffULL;
    uint64_t x1 = (uint64_t)(((unsigned __int128)g0 * cp) >> 64);
    unsigned __int128 y = (unsigned __int128)g1 * cp;
    uint64_t y0 = (uint64_t)y, y1 = (uint64_t)(y >> 64);
    uint64_t z = (y0 >> 1) + x1;
    uint64_t vbp = y1 + (z >> 63);
    return vbp | (((z & MASK63) + MASK63) >> 63);
}

/* v = c * 2^q (c > 0).  Writes the decimal f * 10^e, f with no trailing
 * zeros. */
static void sf_to_decimal(int64_t q, uint64_t c, int dk, uint64_t *f_out, int *e_out) {
    const uint64_t C_MIN = 1ULL << 52;
    const int64_t Q_MIN = -1074;
    uint64_t out = c & 1;
    uint64_t cb = c << 2, cbr = cb + 2, cbl;
    int64_t k;
    if (c != C_MIN || q == Q_MIN) { cbl = cb - 2; k = sf_flog10pow2(q); }
    else                          { cbl = cb - 1; k = sf_flog10threequarterspow2(q); }
    int64_t h = q + sf_flog2pow10(-k) + 2;
    const uint64_t *g = schubfach_g[k - SCHUBFACH_K_MIN];
    uint64_t vb  = sf_rop(g[0], g[1], cb  << h);
    uint64_t vbl = sf_rop(g[0], g[1], cbl << h);
    uint64_t vbr = sf_rop(g[0], g[1], cbr << h);
    uint64_t s = vb >> 2, f;
    int e;
    if (s >= 100) {
        uint64_t sp10 = 10 * (s / 10), tp10 = sp10 + 10;
        int upin = vbl + out <= sp10 << 2;
        int wpin = (tp10 << 2) + out <= vbr;
        if (upin != wpin) { f = upin ? sp10 : tp10; e = (int)k; goto done; }
    }
    {
        uint64_t t = s + 1;
        int uin = vbl + out <= s << 2;
        int win = (t << 2) + out <= vbr;
        if (uin != win) { f = uin ? s : t; e = (int)(k + dk); goto done; }
        int64_t cmp = (int64_t)(vb - ((s + t) << 1));
        f = (cmp < 0 || (cmp == 0 && (s & 1) == 0)) ? s : t;
        e = (int)(k + dk);
    }
done:
    while (f >= 10 && f % 10 == 0) { f /= 10; e++; }
    *f_out = f; *e_out = e;
}

/* The shortest decimal of a finite v > 0 as f * 10^e. */
static void sf_shortest(double v, uint64_t *f, int *e) {
    uint64_t bits;
    memcpy(&bits, &v, 8);
    uint64_t t = bits & ((1ULL << 52) - 1);
    int bq = (int)((bits >> 52) & 0x7ff);
    if (bq != 0) {
        int mq = 1075 - bq;              /* -Q_MIN + 1 - bq */
        uint64_t c = (1ULL << 52) | t;
        if (mq > 0 && mq < 53) {         /* an integer below 2^53: exact */
            uint64_t fi = c >> mq;
            if (fi << mq == c) {
                int ee = 0;
                while (fi >= 10 && fi % 10 == 0) { fi /= 10; ee++; }
                *f = fi; *e = ee; return;
            }
        }
        sf_to_decimal(-mq, c, 0, f, e);
    } else {
        /* Subnormal.  Schubfach (as Java uses it) only guarantees the
         * shortest form among forms of two or more digits, and Java scales
         * the tiniest subnormals up to get two (4.9e-324); JavaScript wants
         * the true shortest (5e-324).  Subnormals are rare, so take the
         * plain route: the fewest digits whose correctly rounded form reads
         * back as v.  Their spacing is uniform, so the correctly rounded
         * p-digit form is in the rounding interval whenever any p-digit
         * form is. */
        char tmp[40];
        for (int p = 1; p <= 17; p++) {
            snprintf(tmp, sizeof tmp, "%.*e", p - 1, v);
            if (strtod(tmp, NULL) != v) continue;
            uint64_t fi = 0;
            const char *c = tmp;
            for (; *c && *c != 'e'; c++) if (*c >= '0' && *c <= '9') fi = fi * 10 + (uint64_t)(*c - '0');
            int ee = atoi(c + 1) - (p - 1);
            while (fi >= 10 && fi % 10 == 0) { fi /= 10; ee++; }
            *f = fi; *e = ee; return;
        }
        sf_to_decimal(-1074, t, 0, f, e);   /* unreachable: 17 digits always round-trip */
    }
}

/* ECMAScript Number::toString(v) for finite v.  buf holds 32 bytes (the
 * longest is "-1.2345678901234567e-308", 24). Returns the length. */
static int march_format_double_js(char *buf, double v) {
    char *o = buf;
    if (v == 0) { *o++ = '0'; return 1; }          /* also -0 */
    if (v < 0) { *o++ = '-'; v = -v; }
    uint64_t f; int e;
    sf_shortest(v, &f, &e);
    char d[20];
    int k = 0;
    { char tmp[20]; int m = 0; while (f) { tmp[m++] = (char)('0' + f % 10); f /= 10; }
      while (m) d[k++] = tmp[--m]; }
    int n = e + k;                                  /* v = 0.d1d2..dk * 10^n */
    if (k <= n && n <= 21) {
        memcpy(o, d, (size_t)k); o += k;
        memset(o, '0', (size_t)(n - k)); o += n - k;
    } else if (0 < n && n <= 21) {
        memcpy(o, d, (size_t)n); o += n;
        *o++ = '.';
        memcpy(o, d + n, (size_t)(k - n)); o += k - n;
    } else if (-6 < n && n <= 0) {
        *o++ = '0'; *o++ = '.';
        memset(o, '0', (size_t)(-n)); o += -n;
        memcpy(o, d, (size_t)k); o += k;
    } else {
        int x = n - 1;
        *o++ = d[0];
        if (k > 1) { *o++ = '.'; memcpy(o, d + 1, (size_t)(k - 1)); o += k - 1; }
        *o++ = 'e';
        *o++ = x < 0 ? '-' : '+';
        if (x < 0) x = -x;
        if (x >= 100) { *o++ = (char)('0' + x / 100); x %= 100; *o++ = (char)('0' + x / 10); *o++ = (char)('0' + x % 10); }
        else if (x >= 10) { *o++ = (char)('0' + x / 10); *o++ = (char)('0' + x % 10); }
        else *o++ = (char)('0' + x);
    }
    return (int)(o - buf);
}

/* ── json_encode_value: Json.to_string in one C pass ─────────────────────────
 *
 * Json.to_string used to build a list of string pieces (one quoted string,
 * one "," / ":" literal, one number string per value), reverse it and join it:
 * a few allocations and refcount operations per value plus a second copy of
 * every byte.  This walks the JsonValue once, writing into a per-thread
 * scratch buffer, and makes ONE string of the exact size at the end.
 *
 * Layout it reads (stdlib/json.march `JsonValue`, tag at +8, field at +16):
 *   0 Null | 1 Bool(i64 0/1) | 2 Number(raw double) | 3 Str(String)
 *   4 Array(List(JsonValue)) | 5 Object(List((String, JsonValue)))
 * List: 0 Nil | 1 Cons(head @+16, tail @+24).  Tuple: +16 key, +24 value.
 * Nullary constructors are static heap objects, so every node is a pointer.
 * THE TAGS MUST MATCH THE CONSTRUCTOR ORDER IN stdlib/json.march.
 *
 * Strings are written as march_json_quote_string writes them, numbers as
 * march_json_number_text does (Json.number_string's builtin).
 *
 * The walk is iterative (an explicit stack), not recursive: it runs on green
 * threads whose C stacks are small. */

typedef struct { char *p; size_t len, cap; } jenc_buf;

static _Thread_local jenc_buf jenc_tls;

static inline void jenc_reserve(jenc_buf *b, size_t extra) {
    if (b->len + extra <= b->cap) return;
    size_t cap = b->cap ? b->cap : 4096;
    while (cap < b->len + extra) cap *= 2;
    char *np = (char *)MR_REALLOC(b->p, b->len, cap);
    if (!np) { fputs("march: out of memory (json encode)\n", stderr); exit(1); }
    b->p = np; b->cap = cap;
}

static inline void jenc_put(jenc_buf *b, const char *s, size_t n) {
    jenc_reserve(b, n);
    memcpy(b->p + b->len, s, n);
    b->len += n;
}

static inline void jenc_byte(jenc_buf *b, char c) {
    jenc_reserve(b, 1);
    b->p[b->len++] = c;
}

/* Write src[0..n) escaped (no quotes) to out; returns bytes written.  out
 * must hold 6*n.  Clean 16-byte chunks are found with one vector compare and
 * copied whole; only a chunk holding a byte to escape goes byte by byte. */
static size_t json_escape_body(char *out, const unsigned char *src, size_t n) {
    static const char hex[] = "0123456789abcdef";
    char *o = out;
    size_t i = 0;
#if defined(__aarch64__) || defined(__ARM_NEON)
    const uint8x16_t k20 = vdupq_n_u8(0x20), kq = vdupq_n_u8('"'), kb = vdupq_n_u8('\\');
    while (i + 16 <= n) {
        uint8x16_t v = vld1q_u8(src + i);
        uint8x16_t m = vorrq_u8(vcltq_u8(v, k20), vorrq_u8(vceqq_u8(v, kq), vceqq_u8(v, kb)));
        if (vmaxvq_u8(m) == 0) { vst1q_u8((uint8_t *)o, v); o += 16; i += 16; continue; }
        break;
    }
#elif defined(__SSE2__)
    const __m128i k1f = _mm_set1_epi8(0x1f), kq = _mm_set1_epi8('"'), kb = _mm_set1_epi8('\\');
    while (i + 16 <= n) {
        __m128i v = _mm_loadu_si128((const __m128i *)(src + i));
        /* v <= 0x1f unsigned  <=>  max(v, 0x1f) == 0x1f */
        __m128i ctrl = _mm_cmpeq_epi8(_mm_max_epu8(v, k1f), k1f);
        __m128i m = _mm_or_si128(ctrl, _mm_or_si128(_mm_cmpeq_epi8(v, kq), _mm_cmpeq_epi8(v, kb)));
        if (_mm_movemask_epi8(m) == 0) { _mm_storeu_si128((__m128i *)o, v); o += 16; i += 16; continue; }
        break;
    }
#endif
    for (; i < n; i++) {
        unsigned char c = src[i];
        if (!json_esc_len[c]) { *o++ = (char)c; continue; }
        *o++ = '\\';
        switch (c) {
        case '"':  *o++ = '"';  break;
        case '\\': *o++ = '\\'; break;
        case '\n': *o++ = 'n';  break;
        case '\r': *o++ = 'r';  break;
        case '\t': *o++ = 't';  break;
        case '\b': *o++ = 'b';  break;
        case '\f': *o++ = 'f';  break;
        default:
            *o++ = 'u'; *o++ = '0'; *o++ = '0';
            *o++ = hex[c >> 4]; *o++ = hex[c & 15];
            break;
        }
#if defined(__aarch64__) || defined(__ARM_NEON) || defined(__SSE2__)
        /* Back to whole chunks once the next 16 bytes are clean. */
        if (((i + 1) & 15) == 0) {
            while (i + 1 + 16 <= n) {
                const unsigned char *s = src + i + 1;
#  if defined(__aarch64__) || defined(__ARM_NEON)
                uint8x16_t v = vld1q_u8(s);
                uint8x16_t m = vorrq_u8(vcltq_u8(v, k20), vorrq_u8(vceqq_u8(v, kq), vceqq_u8(v, kb)));
                if (vmaxvq_u8(m) != 0) break;
                vst1q_u8((uint8_t *)o, v);
#  else
                __m128i v = _mm_loadu_si128((const __m128i *)s);
                __m128i ctrl = _mm_cmpeq_epi8(_mm_max_epu8(v, k1f), k1f);
                __m128i m = _mm_or_si128(ctrl, _mm_or_si128(_mm_cmpeq_epi8(v, kq), _mm_cmpeq_epi8(v, kb)));
                if (_mm_movemask_epi8(m) != 0) break;
                _mm_storeu_si128((__m128i *)o, v);
#  endif
                o += 16; i += 16;
            }
        }
#endif
    }
    return (size_t)(o - out);
}

static inline void jenc_string(jenc_buf *b, const march_string *s) {
    size_t n = (size_t)s->len;
    jenc_reserve(b, 6 * n + 2);
    char *o = b->p + b->len;
    *o++ = '"';
    o += json_escape_body(o, (const unsigned char *)s->data, n);
    *o++ = '"';
    b->len = (size_t)(o - b->p);
}

/* A JSON number's text: any finite f as JavaScript writes it (the shortest
 * decimal that reads back as exactly f), NaN and the infinities -- which
 * JSON cannot represent -- as null.  An integral |f| < 2^53 takes a direct
 * path: its exact digits ARE its shortest form.  (Above 2^53 they are not:
 * JavaScript writes 2^62 + 1024 as 4611686018427389000, not ...904.)
 * Writes at most 32 bytes to buf; returns the length. */
static int march_json_number_text(char *buf, double f) {
    if (f > -9007199254740992.0 && f < 9007199254740992.0) {
        int64_t fi = (int64_t)trunc(f);
        if ((double)fi == f) {
            uint64_t u = fi < 0 ? (uint64_t)0 - (uint64_t)fi : (uint64_t)fi;
            char tmp[24];
            char *e = tmp + sizeof tmp, *p = e;
            while (u >= 100) {
                unsigned r = (unsigned)(u % 100);
                u /= 100;
                p -= 2; memcpy(p, march_dec_pairs + 2 * r, 2);
            }
            if (u >= 10) { p -= 2; memcpy(p, march_dec_pairs + 2 * u, 2); }
            else         { *--p = (char)('0' + u); }
            if (fi < 0) *--p = '-';
            memcpy(buf, p, (size_t)(e - p));
            return (int)(e - p);
        }
    }
    if (!(f == f && f - f == 0.0)) { memcpy(buf, "null", 4); return 4; }
    return march_format_double_js(buf, f);
}

/* json_number_string(f): Json.number_string's text for f, as a String. */
void *march_json_number_string(double f) {
    char buf[40];
    int n = march_json_number_text(buf, f);
    return march_string_lit(buf, n);
}

static void jenc_number(jenc_buf *b, double f) {
    jenc_reserve(b, 40);
    b->len += (size_t)march_json_number_text(b->p + b->len, f);
}


#define JV_TAG(p)    (*(const int32_t *)((const char *)(p) + 8))
#define JV_F0(p)     (*(void *const *)((const char *)(p) + 16))
#define JV_F1(p)     (*(void *const *)((const char *)(p) + 24))

typedef struct { const void *cell; int is_obj; int first; } jenc_frame;

/* Writes a scalar, or opens a container and pushes its frame. */
static inline void jenc_value(jenc_buf *b, const void *v,
                              jenc_frame **stk, size_t *sp, size_t *scap) {
    switch (JV_TAG(v)) {
    case 0: jenc_put(b, "null", 4); break;
    case 1:
        if (*(const int64_t *)((const char *)v + 16)) jenc_put(b, "true", 4);
        else jenc_put(b, "false", 5);
        break;
    case 2: jenc_number(b, *(const double *)((const char *)v + 16)); break;
    case 3: jenc_string(b, (const march_string *)JV_F0(v)); break;
    case 4: case 5: {
        int is_obj = JV_TAG(v) == 5;
        jenc_byte(b, is_obj ? '{' : '[');
        if (*sp == *scap) {
            *scap *= 2;
            jenc_frame *ns = (jenc_frame *)MR_REALLOC(*stk, *sp * sizeof **stk, *scap * sizeof **stk);
            if (!ns) { fputs("march: out of memory (json encode)\n", stderr); exit(1); }
            *stk = ns;
        }
        (*stk)[(*sp)++] = (jenc_frame){ JV_F0(v), is_obj, 1 };
        break;
    }
    default:
        fprintf(stderr, "march: json_encode_value: not a JsonValue (tag %d)\n", JV_TAG(v));
        exit(1);
    }
}

void *march_json_encode_value(void *v) {
    jenc_buf *b = &jenc_tls;
    b->len = 0;
    jenc_frame local[32];
    jenc_frame *stk = local;
    size_t sp = 0, scap = 32;
    int heap_stk = 0;

    jenc_value(b, v, &stk, &sp, &scap);
    while (sp > 0) {
        jenc_frame *f = &stk[sp - 1];
        const void *cell = f->cell;
        if (!cell || JV_TAG(cell) == 0) {
            jenc_byte(b, f->is_obj ? '}' : ']');
            sp--;
            continue;
        }
        const void *head = JV_F0(cell);
        f->cell = JV_F1(cell);
        if (!f->first) jenc_byte(b, ',');
        f->first = 0;
        if (f->is_obj) {
            jenc_string(b, (const march_string *)JV_F0(head));
            jenc_byte(b, ':');
            head = JV_F1(head);
        }
        if (stk == local && sp == scap) {
            /* Leaving the on-stack array: move to the heap before growing. */
            jenc_frame *hs = (jenc_frame *)malloc(scap * 2 * sizeof *hs);
            if (!hs) { fputs("march: out of memory (json encode)\n", stderr); exit(1); }
            memcpy(hs, local, sp * sizeof *hs);
            stk = hs; scap *= 2; heap_stk = 1;
        }
        jenc_value(b, head, &stk, &sp, &scap);
    }
    if (heap_stk) free(stk);

    march_string *r = march_string_alloc((int64_t)b->len);
    memcpy(r->data, b->p, b->len);
    r->data[b->len] = '\0';
    str_stats_copied((int64_t)b->len);
    /* Do not let one huge response pin a huge scratch buffer per thread. */
    if (b->cap > MR_SCRATCH_KEEP) { free(b->p); b->p = NULL; b->cap = 0; }
    return r;
}
