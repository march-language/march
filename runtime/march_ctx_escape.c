/* Contextual escapers for the ~H sigil. See march_ctx_escape.h for the
 * two-pass calling convention and the id contract, and
 * specs/security/README.md for which escaper applies in which parse context.
 *
 * Deliberately free of runtime dependencies (no allocator, no march_string) so
 * test/test_ctx_escape.c can link it on its own.
 *
 * The browser runtime runs this same code: march_runtime_wasm.c #includes this
 * file with MARCH_CTX_ESCAPE_FREESTANDING defined, since a wasm32 module links
 * no C library.  The escapers are a security boundary, so there must be one
 * copy of them. */

#include "march_ctx_escape.h"

#include <stdint.h>

#ifdef MARCH_CTX_ESCAPE_FREESTANDING
/* -ffreestanding turns off the compiler's own expansion of memcpy, and this
 * code copies words with it. */
#define memcpy(d, s, n) __builtin_memcpy((d), (s), (n))
static size_t esc_strlen(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
static int esc_streq(const char *a, const char *b) {
    while (*a && *a == *b) { a++; b++; }
    return *a == *b;
}
#else
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define esc_strlen strlen
#define esc_streq(a, b) (strcmp((a), (b)) == 0)
#endif

/* Small append helper. [out] may be NULL, in which case we only count. */
typedef struct { char *out; size_t n; } sink;

static void put(sink *s, const char *bytes, size_t len) {
    if (s->out) memcpy(s->out + s->n, bytes, len);
    s->n += len;
}

static void put1(sink *s, char c) {
    if (s->out) s->out[s->n] = c;
    s->n += 1;
}

static void put_str(sink *s, const char *z) { put(s, z, esc_strlen(z)); }

static void put_hex2(sink *s, unsigned char c) {
    static const char hexd[] = "0123456789ABCDEF";
    put1(s, hexd[(c >> 4) & 0xF]);
    put1(s, hexd[c & 0xF]);
}

static int is_unreserved(unsigned char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
        || (c >= '0' && c <= '9')
        || c == '-' || c == '_' || c == '.' || c == '~';
}

/* ── HTML / attribute ─────────────────────────────────────────────────────
 * The backtick is escaped in attribute values because old IE accepted it as an
 * attribute delimiter, so a value containing one could break out of a
 * double-quoted attribute. It is harmless to escape it in PCDATA too, but we
 * keep the two distinct so the PCDATA output stays minimal. */
/* Bytes each character ADDS when escaped: "&amp;" replaces 1 byte with 5,
 * so '&' adds 4.  Row 0 is element content, row 1 an attribute value. */
static const unsigned char html_extra_tbl[2][256] = {
    { ['&'] = 4, ['<'] = 3, ['>'] = 3, ['"'] = 5, ['\''] = 4 },
    { ['&'] = 4, ['<'] = 3, ['>'] = 3, ['"'] = 5, ['\''] = 4, ['`'] = 4 },
};

#if defined(__ARM_NEON) || defined(__aarch64__)
#include <arm_neon.h>
#define HTML_ESC_SIMD 1
#define HTML_ESC_NEON 1
/* Per-lane bytes ADDED by escaping the 16 bytes at [p] (0 where a byte needs
 * nothing); the five/six match masks are disjoint, so OR-ing the weighted
 * masks gives each lane its own weight. */
static inline uint8x16_t html_chunk_weights(const unsigned char *p, int attr) {
    uint8x16_t v = vld1q_u8(p);
    uint8x16_t w = vorrq_u8(
        vorrq_u8(vandq_u8(vceqq_u8(v, vdupq_n_u8('&')), vdupq_n_u8(4)),
                 vandq_u8(vceqq_u8(v, vdupq_n_u8('<')), vdupq_n_u8(3))),
        vorrq_u8(vandq_u8(vceqq_u8(v, vdupq_n_u8('>')), vdupq_n_u8(3)),
                 vandq_u8(vceqq_u8(v, vdupq_n_u8('"')), vdupq_n_u8(5))));
    w = vorrq_u8(w, vandq_u8(vceqq_u8(v, vdupq_n_u8('\'')), vdupq_n_u8(4)));
    if (attr) w = vorrq_u8(w, vandq_u8(vceqq_u8(v, vdupq_n_u8('`')), vdupq_n_u8(4)));
    return w;
}
/* A 64-bit mask with a nibble of ones for each lane of [w] that is nonzero. */
static inline uint64_t html_nibble_mask(uint8x16_t w) {
    uint8x16_t m = vtstq_u8(w, w);
    return vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(m), 4)), 0);
}
/* Nonzero when any of the 16 bytes at [p] needs escaping. */
static inline __attribute__((unused)) int html_chunk_special(const unsigned char *p, int attr) {
    return vmaxvq_u8(html_chunk_weights(p, attr)) != 0;
}
#elif defined(__SSE2__)
#include <emmintrin.h>
#define HTML_ESC_SIMD 1
static inline int html_chunk_special(const unsigned char *p, int attr) {
    __m128i v = _mm_loadu_si128((const __m128i *)p);
    __m128i m = _mm_or_si128(_mm_or_si128(_mm_cmpeq_epi8(v, _mm_set1_epi8('&')), _mm_cmpeq_epi8(v, _mm_set1_epi8('<'))),
                             _mm_or_si128(_mm_cmpeq_epi8(v, _mm_set1_epi8('>')), _mm_cmpeq_epi8(v, _mm_set1_epi8('"'))));
    m = _mm_or_si128(m, _mm_cmpeq_epi8(v, _mm_set1_epi8('\'')));
    if (attr) m = _mm_or_si128(m, _mm_cmpeq_epi8(v, _mm_set1_epi8('`')));
    return _mm_movemask_epi8(m) != 0;
}
#endif

size_t march_html_escape_extra(const char *src, size_t len, int attr) {
    const unsigned char *d = (const unsigned char *)src;
    const unsigned char *tbl = html_extra_tbl[attr ? 1 : 0];
    size_t i = 0, extra = 0;
#if defined(HTML_ESC_NEON)
    for (; i + 16 <= len; i += 16) extra += vaddvq_u8(html_chunk_weights(d + i, attr));
#elif defined(HTML_ESC_SIMD)
    for (; i + 16 <= len; i += 16) {
        if (!html_chunk_special(d + i, attr)) continue;
        for (size_t j = i; j < i + 16; j++) extra += tbl[d[j]];
    }
#endif
    for (; i < len; i++) extra += tbl[d[i]];
    return extra;
}

/* Write one possibly-special byte; returns the bytes written. */
static inline size_t html_put(char *o, unsigned char c, int attr) {
    switch (c) {
    case '&':  memcpy(o, "&amp;", 5);  return 5;
    case '<':  memcpy(o, "&lt;", 4);   return 4;
    case '>':  memcpy(o, "&gt;", 4);   return 4;
    case '"':  memcpy(o, "&quot;", 6); return 6;
    case '\'': memcpy(o, "&#39;", 5);  return 5;
    case '`':
        if (attr) { memcpy(o, "&#96;", 5); return 5; }
        *o = (char)c; return 1;
    default:   *o = (char)c; return 1;
    }
}

/* Branchless write tables: for each byte, its replacement packed little-endian
 * into a word (the byte itself when it needs no escaping) and its length.
 * The hot loop stores the whole word and advances by the length, so a byte
 * costs one load, one store and one add whatever it is.  Built once. */
static uint64_t html_rep_word[2][256];
static unsigned char html_rep_len[2][256];
static int html_rep_ready = 0;

static void html_rep_init(void) {
    for (int t = 0; t < 2; t++)
        for (int c = 0; c < 256; c++) {
            char b[8] = {0};
            size_t n = html_put(b, (unsigned char)c, t);
            uint64_t w = 0;
            memcpy(&w, b, 8);
            html_rep_word[t][c] = w;
            html_rep_len[t][c] = (unsigned char)n;
        }
    __atomic_store_n(&html_rep_ready, 1, __ATOMIC_RELEASE);
}

size_t march_html_escape_write_n(char *out, size_t out_len, const char *src, size_t len, int attr) {
    if (!__atomic_load_n(&html_rep_ready, __ATOMIC_ACQUIRE)) html_rep_init();
    const unsigned char *d = (const unsigned char *)src;
    const int t = attr ? 1 : 0;
    const uint64_t *rw = html_rep_word[t];
    const unsigned char *rl = html_rep_len[t];
    char *o = out;
    size_t i = 0;
    /* A word store writes 8 bytes, so it is only used while at least 8
       bytes of output remain: [safe] counts down the output still to come,
       and the last few bytes are copied at their exact length. */
    size_t safe = out_len;
#if defined(HTML_ESC_NEON)
    for (; i + 16 <= len; i += 16) {
        uint64_t mask = html_nibble_mask(html_chunk_weights(d + i, attr));
        if (!mask) { memcpy(o, d + i, 16); o += 16; safe -= 16; continue; }
        /* The chunk in a padded buffer, so a clean run can always be moved
           with one fixed 16-byte store (its tail is overwritten by what
           follows) instead of a variable-length memcpy call. */
        unsigned char tmp[32];
        vst1q_u8(tmp, vld1q_u8(d + i));
        size_t pos = 0;
        while (mask) {
            size_t b = (size_t)__builtin_ctzll(mask) >> 2;
            size_t run = b - pos;
            if (safe >= 16) vst1q_u8((unsigned char *)o, vld1q_u8(tmp + pos));
            else memcpy(o, tmp + pos, run);
            o += run; safe -= run;
            unsigned char c = tmp[b];
            if (safe >= 8) { uint64_t w = rw[c]; memcpy(o, &w, 8); }
            else memcpy(o, &rw[c], rl[c]);
            o += rl[c]; safe -= rl[c];
            pos = b + 1;
            mask &= ~(0xFULL << (b * 4));
        }
        size_t run = 16 - pos;
        if (safe >= 16) vst1q_u8((unsigned char *)o, vld1q_u8(tmp + pos));
        else memcpy(o, tmp + pos, run);
        o += run; safe -= run;
    }
#elif defined(HTML_ESC_SIMD)
    for (; i + 16 <= len; i += 16) {
        if (!html_chunk_special(d + i, attr)) {
            memcpy(o, d + i, 16); o += 16; safe -= 16; continue;
        }
        for (size_t j = i; j < i + 16; j++) {
            unsigned char c = d[j];
            if (safe >= 8) {
                uint64_t w = rw[c];
                memcpy(o, &w, 8);
            } else {
                memcpy(o, &rw[c], rl[c]);
            }
            o += rl[c]; safe -= rl[c];
        }
    }
#endif
    for (; i < len; i++) {
        unsigned char c = d[i];
        if (safe >= 8) {
            uint64_t w = rw[c];
            memcpy(o, &w, 8);
        } else {
            memcpy(o, &rw[c], rl[c]);
        }
        o += rl[c]; safe -= rl[c];
    }
    return (size_t)(o - out);
}

size_t march_html_escape_write(char *out, const char *src, size_t len, int attr) {
    return march_html_escape_write_n(out, len + march_html_escape_extra(src, len, attr),
                                     src, len, attr);
}

static void esc_html_like(sink *s, const char *src, size_t len, int attr) {
    if (s->out) s->n += march_html_escape_write(s->out + s->n, src, len, attr);
    else        s->n += len + march_html_escape_extra(src, len, attr);
}

/* ── URL component ───────────────────────────────────────────────────────
 * One table lookup per byte, and whole 16-byte chunks of unreserved bytes
 * (the usual id or slug) checked with one vector compare and copied as is.
 * The old loop went through put1 for every byte -- a branch on the sink and a
 * store of its count each time -- and ran twice per hole (size, then write):
 * about 1 ns a byte, 69% of a page whose links carry path or query holes. */
static const unsigned char url_unres_tbl[256] = {
    0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
    0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,0,1,1,1,1,1,1,1,1,1,1,0,0,0,0,0,0,
    0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,0,0,0,0,1,
    0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,0,0,0,1,0,
    0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
    0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
    0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
    0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
};

#if defined(__aarch64__) || defined(__ARM_NEON)
static inline int url_chunk_clean(const unsigned char *p) {
    uint8x16_t v = vld1q_u8(p);
    uint8x16_t lo = vorrq_u8(v, vdupq_n_u8(0x20));
    uint8x16_t ok = vcltq_u8(vsubq_u8(lo, vdupq_n_u8('a')), vdupq_n_u8(26));
    ok = vorrq_u8(ok, vcltq_u8(vsubq_u8(v, vdupq_n_u8('0')), vdupq_n_u8(10)));
    ok = vorrq_u8(ok, vorrq_u8(vceqq_u8(v, vdupq_n_u8('-')), vceqq_u8(v, vdupq_n_u8('_'))));
    ok = vorrq_u8(ok, vorrq_u8(vceqq_u8(v, vdupq_n_u8('.')), vceqq_u8(v, vdupq_n_u8('~'))));
    return vminvq_u8(ok) == 0xFF;
}
#  define URL_ESC_SIMD 1
#elif defined(__SSE2__)
/* x <= k, unsigned */
#  define URL_LE_U8(x, k) _mm_cmpeq_epi8(_mm_min_epu8((x), _mm_set1_epi8((char)(k))), (x))
static inline int url_chunk_clean(const unsigned char *p) {
    __m128i v = _mm_loadu_si128((const __m128i *)p);
    __m128i lo = _mm_or_si128(v, _mm_set1_epi8(0x20));
    __m128i ok = URL_LE_U8(_mm_sub_epi8(lo, _mm_set1_epi8('a')), 25);
    ok = _mm_or_si128(ok, URL_LE_U8(_mm_sub_epi8(v, _mm_set1_epi8('0')), 9));
    ok = _mm_or_si128(ok, _mm_or_si128(_mm_cmpeq_epi8(v, _mm_set1_epi8('-')), _mm_cmpeq_epi8(v, _mm_set1_epi8('_'))));
    ok = _mm_or_si128(ok, _mm_or_si128(_mm_cmpeq_epi8(v, _mm_set1_epi8('.')), _mm_cmpeq_epi8(v, _mm_set1_epi8('~'))));
    return _mm_movemask_epi8(ok) == 0xFFFF;
}
#  define URL_ESC_SIMD 1
#endif

size_t march_url_component_write(char *out, const char *src, size_t len) {
    static const char hexd[] = "0123456789ABCDEF";
    const unsigned char *d = (const unsigned char *)src;
    char *o = out;
    size_t i = 0;
#if defined(URL_ESC_SIMD)
    for (; i + 16 <= len; i += 16) {
        if (url_chunk_clean(d + i)) { memcpy(o, d + i, 16); o += 16; continue; }
        for (size_t j = i; j < i + 16; j++) {
            unsigned char c = d[j];
            if (url_unres_tbl[c]) *o++ = (char)c;
            else { o[0] = '%'; o[1] = hexd[c >> 4]; o[2] = hexd[c & 15]; o += 3; }
        }
    }
#endif
    for (; i < len; i++) {
        unsigned char c = d[i];
        if (url_unres_tbl[c]) *o++ = (char)c;
        else { o[0] = '%'; o[1] = hexd[c >> 4]; o[2] = hexd[c & 15]; o += 3; }
    }
    return (size_t)(o - out);
}

static size_t url_component_len(const char *src, size_t len) {
    const unsigned char *d = (const unsigned char *)src;
    size_t i = 0, n = len;
#if defined(URL_ESC_SIMD)
    for (; i + 16 <= len; i += 16) {
        if (url_chunk_clean(d + i)) continue;
        for (size_t j = i; j < i + 16; j++) n += url_unres_tbl[d[j]] ? 0 : 2;
    }
#endif
    for (; i < len; i++) n += url_unres_tbl[d[i]] ? 0 : 2;
    return n;
}

static void esc_url_component(sink *s, const char *src, size_t len) {
    if (s->out) s->n += march_url_component_write(s->out + s->n, src, len);
    else        s->n += url_component_len(src, len);
}

/* ── URL path ──────────────────────────────────────────────────────────────
 * A component, except that a value of nothing but dots is a dot segment once
 * it fills a path segment, and percent-encoding cannot stop that (`%2e` is
 * `.` to the URL parser). Replaced with an inert token instead. Query and
 * fragment holes keep the plain component escaper. Mirrors Escape.url_path in
 * lib/ctxesc/escape.ml. */
static void esc_url_path(sink *s, const char *src, size_t len) {
    int all_dots = len > 0;
    for (size_t i = 0; i < len && all_dots; i++)
        if (src[i] != '.') all_dots = 0;
    if (all_dots) { put_str(s, MARCH_URL_DOT_SEGMENT_REPLACEMENT); return; }
    esc_url_component(s, src, len);
}

/* ── Whole URL ─────────────────────────────────────────────────────────────
 * A hole at the start of a url attribute IS the whole URL, so the value can
 * choose its own scheme. Only an allowlist is safe here: `javascript:` and
 * `data:` both execute.
 *
 * Browsers strip leading whitespace and C0 control characters before parsing a
 * URL, and ignore them *within* a scheme. So `java\tscript:` and
 * `  javascript:` are both live vectors against a naive prefix check. We
 * therefore extract the candidate scheme by skipping those bytes entirely,
 * rather than comparing a prefix of the raw input.
 *
 * A colon only introduces a scheme if everything before it looks like one
 * (ALPHA *( ALPHA / DIGIT / "+" / "-" / "." )). `/a/b:c` has a slash first, so
 * it is a path, not a scheme -- which is why we stop at the first `/`, `?` or
 * `#`. */
static int url_scheme_is_allowed(const char *src, size_t len) {
    char scheme[16];
    size_t n = 0;
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)src[i];
        /* skip bytes a browser would ignore while reading the scheme */
        if (c <= 0x20 || c == 0x7F) continue;
        if (c == ':') {
            if (n == 0) return 0;  /* ":" with no scheme -- not a URL we know */
            scheme[n] = '\0';
            return esc_streq(scheme, "http")
                || esc_streq(scheme, "https")
                || esc_streq(scheme, "mailto")
                || esc_streq(scheme, "tel")
                || esc_streq(scheme, "ftp");
        }
        /* Anything that ends the scheme means there was none: the value is a
           relative reference (path, query or fragment), which is safe. */
        if (c == '/' || c == '?' || c == '#') return 1;
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
              || (c >= '0' && c <= '9')
              || c == '+' || c == '-' || c == '.')) {
            /* not scheme-shaped, so this cannot be a scheme -- relative */
            return 1;
        }
        if (n >= sizeof(scheme) - 1) return 0;  /* absurdly long: reject */
        scheme[n++] = (char)(c >= 'A' && c <= 'Z' ? c - 'A' + 'a' : c);
    }
    return 1;  /* no colon at all -- relative reference */
}

int march_url_whole_allowed(const char *src, size_t len) {
    return url_scheme_is_allowed(src, len);
}

static void esc_url_whole(sink *s, const char *src, size_t len) {
    if (!url_scheme_is_allowed(src, len)) {
        put_str(s, MARCH_URL_UNSAFE_REPLACEMENT);
        return;
    }
    /* An allowed URL still sits inside an attribute, so it must not be able to
       close it. Escape the HTML-significant bytes and leave the rest -- we
       must NOT percent-encode here, or every legitimate `?a=b&c=d` would
       break. */
    esc_html_like(s, src, len, 1);
}

/* ── JS string ─────────────────────────────────────────────────────────────
 * For a hole inside a JS string literal -- a position the context table now
 * proves, rather than assumes. Beyond the usual escapes:
 *  - `</script` ends the element even inside a string literal, and `<!--`
 *    starts an HTML comment that some parsers honour inside <script>; both are
 *    neutralised by escaping `<` and `>`.
 *  - U+2028 and U+2029 are line terminators in JS but legal inside a JSON
 *    string, so a JSON-safe encoder is not JS-safe.
 *
 * Both quote characters are escaped NUMERICALLY rather than with a backslash,
 * because a JS string can live inside an HTML attribute
 * (onclick="f('${x}')") and a backslash-escaped quote still contains the quote
 * BYTE -- HTML has never heard of the backslash, so the attribute just ends
 * there. The \u00XX spellings mean the same thing to a JS parser and contain
 * no quote byte, which makes "an escaped hole never emits a raw quote" hold
 * for every escaper here without exception. (Escaping `=` is what kept the
 * backslash spelling from being exploitable -- a value that broke out still
 * could not write onerror= -- and relying on the second line of defence for
 * the first one's failure is not a position to stay in.) */
static void esc_js_string(sink *s, const char *src, size_t len) {
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)src[i];
        /* U+2028 / U+2029 arrive as UTF-8 E2 80 A8 / E2 80 A9 */
        if (c == 0xE2 && i + 2 < len
            && (unsigned char)src[i + 1] == 0x80
            && ((unsigned char)src[i + 2] == 0xA8
                || (unsigned char)src[i + 2] == 0xA9)) {
            put_str(s, (unsigned char)src[i + 2] == 0xA8 ? "\\u2028" : "\\u2029");
            i += 2;
            continue;
        }
        switch (c) {
        case '"':  put_str(s, "\\u0022"); break;
        case '\'': put_str(s, "\\u0027"); break;
        case '\\': put_str(s, "\\\\"); break;
        case '\n': put_str(s, "\\n"); break;
        case '\r': put_str(s, "\\r"); break;
        case '\t': put_str(s, "\\t"); break;
        case '<':  put_str(s, "\\u003c"); break;
        case '>':  put_str(s, "\\u003e"); break;
        case '&':  put_str(s, "\\u0026"); break;
        case '=':  put_str(s, "\\u003d"); break;
        default:
            if (c < 0x20) { put_str(s, "\\u00"); put_hex2(s, c); }
            else put1(s, (char)c);
        }
    }
}

/* ── JS expression position ────────────────────────────────────────────────
 * For a hole that is NOT inside a string literal: `<script>var x = ${p}` or an
 * `on*` handler outside any literal. Mirrors Escape.js_expr in
 * lib/ctxesc/escape.ml.
 *
 * esc_js_string is WRONG here, and shipping it here was the 2026-08-20
 * vulnerability: it escapes the delimiters of a literal the template never
 * opened, so a payload built from identifiers, dots and parens --
 * alert(document.cookie) -- contains nothing it touches and runs as written.
 * No encoding makes an arbitrary string safe as bare JS CODE. The only sound
 * move is to stop it being code, so this escaper supplies the delimiters the
 * template did not and the value lands as a JS STRING: inert, and still
 * legible at the far end. That also repairs the honest-input direction of the
 * same bug, where the string escaper turned `1 < 2` into `1 < 2`.
 *
 * Single quotes. esc_js_string escapes both quote characters numerically, so
 * the output contains exactly two raw quote bytes -- the two added here. That
 * is what lets ONE escaper serve a <script> body and a double-quoted on* attr:
 * the body can close neither the JS literal nor the HTML attribute. A
 * SINGLE-quoted on* attribute is the one context these delimiters would break
 * out of, and the context table rejects a hole there at compile time instead.
 *
 * Values that must reach JS as code go through Html.trust_js, which bypasses
 * escaping entirely and never arrives here. */
static void esc_js_expr(sink *s, const char *src, size_t len) {
    put1(s, '\'');
    esc_js_string(s, src, len);
    put1(s, '\'');
}

/* CSS -- two positions, two escapers; see march_ctx_escape.h.
 *
 * Both allow calls to an ALLOWLISTED set of functions. An earlier version
 * escaped every `(`, which is safe but broke real templates: `var(--text-muted)`
 * became `var\28 --text-muted\29 `, and a whole declaration interpolated after a
 * `;` was destroyed entirely. Both shapes occur in forgepm. A denylist of
 * `expression(` / `url(` is not credible -- CSS has too many routes to a URL --
 * so the rule is: a function call survives only if its name is on the list.
 *
 * `url(`, `expression(`, `image-set(`, `element(` and `attr(` are all absent
 * from the list, so they are escaped like any other unknown identifier. */

static const char *const css_fn_allow[] = {
    "var", "calc", "min", "max", "clamp",
    "rgb", "rgba", "hsl", "hsla",
    "translate", "translatex", "translatey", "translate3d",
    "scale", "scalex", "scaley", "rotate", "rotatex", "rotatey", "rotatez",
    "skew", "skewx", "skewy", "matrix", "matrix3d", "perspective",
    "cubic-bezier", "steps",
    "linear-gradient", "radial-gradient", "conic-gradient",
    "repeating-linear-gradient", "repeating-radial-gradient",
    NULL
};

static int css_fn_allowed(const char *name, size_t len) {
    if (len == 0 || len > 32) return 0;
    char low[33];
    for (size_t i = 0; i < len; i++) {
        char c = name[i];
        low[i] = (c >= 'A' && c <= 'Z') ? (char)(c - 'A' + 'a') : c;
    }
    low[len] = '\0';
    for (int i = 0; css_fn_allow[i]; i++)
        if (esc_streq(low, css_fn_allow[i])) return 1;
    return 0;
}

/* A byte of a non-ASCII character is a letter to CSS, and stays as it is (a
 * CSS escape names a code point, so escaping its bytes one by one would show
 * other characters).  Counting it here, not only in css_plain, keeps an
 * accented letter followed by `var(` from passing as a call of the allowed
 * `var`. */
static int css_ident_char(unsigned char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
        || (c >= '0' && c <= '9') || c == '-' || c == '_' || c >= 0x80;
}

/* Plain value bytes, excluding the structural ones handled per-mode. */
static int css_plain(unsigned char c, int decl) {
    if (css_ident_char(c)) return 1;
    if (c == '#' || c == '%' || c == '.' || c == ',' || c == ' ') return 1;
    if (decl && (c == ':' || c == ';')) return 1;
    return 0;
}

/* Decide, in one pass, whether the whole string is safe-shaped: every `(` is
 * preceded by an allowlisted function name, parens balance, and every other
 * byte is a plain value byte. Anything else and we escape EVERYTHING strictly
 * -- a partially-escaped CSS string is far harder to reason about than a wholly
 * escaped one, and the strict form is always safe. */
static int css_is_safe_shaped(const char *s, size_t len, int decl) {
    size_t i = 0;
    int depth = 0;
    while (i < len) {
        unsigned char c = (unsigned char)s[i];
        if (css_ident_char(c)) {
            size_t j = i;
            while (j < len && css_ident_char((unsigned char)s[j])) j++;
            if (j < len && s[j] == '(') {
                if (!css_fn_allowed(s + i, j - i)) return 0;
                depth++;
                i = j + 1;
                continue;
            }
            i = j;
            continue;
        }
        if (c == ')') {
            if (depth == 0) return 0;
            depth--; i++; continue;
        }
        if (c == '(') return 0;  /* `(` with no function name before it */
        if (!css_plain(c, decl)) return 0;
        i++;
    }
    return depth == 0;
}

static void esc_css(sink *s, const char *src, size_t len, int decl) {
    if (css_is_safe_shaped(src, len, decl)) {
        put(s, src, len);
        return;
    }
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)src[i];
        if (css_plain(c, decl)) put1(s, (char)c);
        else {
            put1(s, '\\');
            put_hex2(s, c);
            put1(s, ' ');  /* terminate the escape so the next char is literal */
        }
    }
}

/* CSS url(...) -- the one place three languages nest at once.
 *
 * A hole here must be safe as ALL of:
 *   a URL          -> the scheme allowlist applies; javascript:/data: are out
 *   a CSS url-token-> it must not close the paren or the quoting
 *   an HTML attr   -> when the CSS lives in style="...", it must not close that
 *
 * Neither existing escaper is right. esc_css mangles the slashes, so a
 * perfectly good url(/img/logo.png) came out as url(\2F img\2F logo.png) and
 * broke. esc_url_whole leaves `)` alone, so a value could close the url() and
 * start writing CSS.
 *
 * So: run the same scheme allowlist, then percent-encode only the characters
 * that are structural in CSS or HTML, and let the rest of the URL through
 * intact. Percent-encoding is the right tool because the URL layer decodes it
 * AFTER CSS and HTML have finished parsing, so the escape survives to mean what
 * it said. */
static int css_url_safe(unsigned char c) {
    if (is_unreserved(c)) return 1;
    /* URL structure that must survive verbatim or the reference breaks */
    switch (c) {
    case '/': case ':': case '?': case '#': case '@': case '[': case ']':
    case '!': case '$': case '&': case '*': case '+': case ',': case ';':
    case '=': case '%':
        return 1;
    default:
        return 0;
    }
    /* Deliberately NOT safe, and each for a specific reason:
         ( )   would close or nest the url()
         " '   would close the CSS string, or the HTML attribute
         < >   defensive: keeps the value inert if it ever lands in markup
         \     starts a CSS escape
         space and control bytes terminate a CSS url-token */
}

/* [attr]: the url( is in a style attribute. The browser decodes that value's
   character references before the CSS parser runs, so a `&` kept verbatim lets
   the value write any byte it likes, a `)` included. `&amp;` decodes back to
   the `&` the URL meant. In a <style> body nothing is decoded and `&` stays. */
static void esc_css_url(sink *s, const char *src, size_t len, int attr) {
    if (!url_scheme_is_allowed(src, len)) {
        put_str(s, MARCH_URL_UNSAFE_REPLACEMENT);
        return;
    }
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)src[i];
        if (attr && c == '&') put_str(s, "&amp;");
        else if (css_url_safe(c)) put1(s, (char)c);
        else { put1(s, '%'); put_hex2(s, c); }
    }
}

size_t march_ctx_escape(int escaper_id, const char *src, size_t len, char *out) {
    sink s = { out, 0 };
    switch (escaper_id) {
    case MARCH_ESC_HTML:          esc_html_like(&s, src, len, 0); break;
    case MARCH_ESC_ATTR:          esc_html_like(&s, src, len, 1); break;
    case MARCH_ESC_URL_COMPONENT: esc_url_component(&s, src, len); break;
    case MARCH_ESC_URL_WHOLE:     esc_url_whole(&s, src, len); break;
    case MARCH_ESC_CSS_VALUE:     esc_css(&s, src, len, 0); break;
    case MARCH_ESC_CSS_DECL:      esc_css(&s, src, len, 1); break;
    case MARCH_ESC_CSS_URL:       esc_css_url(&s, src, len, 0); break;
    case MARCH_ESC_CSS_URL_ATTR:  esc_css_url(&s, src, len, 1); break;
    case MARCH_ESC_JS_STRING:     esc_js_string(&s, src, len); break;
    case MARCH_ESC_JS_EXPR:       esc_js_expr(&s, src, len); break;
    case MARCH_ESC_URL_PATH:      esc_url_path(&s, src, len); break;
    case MARCH_ESC_NONE:          put(&s, src, len); break;
    default:
        /* An id the runtime does not know means the emitter and the runtime
           disagree. Passing the value through unescaped would be the wrong way
           to fail. */
#ifdef MARCH_CTX_ESCAPE_FREESTANDING
        __builtin_trap();
#else
        fprintf(stderr,
                "march_ctx_escape: unknown escaper id %d (valid 0..%d). The "
                "emitter in lib/tir and runtime/march_ctx_escape.h have "
                "diverged.\n",
                escaper_id, MARCH_ESC__COUNT - 1);
        abort();
#endif
    }
    return s.n;
}

#ifdef MARCH_CTX_ESCAPE_FREESTANDING
#undef memcpy
#endif
