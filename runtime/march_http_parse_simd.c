/* runtime/march_http_parse_simd.c — SIMD-accelerated HTTP/1.x request parser.
 *
 * Fast path: SSE4.2 PCMPESTRI scans 16 bytes per cycle to locate HTTP
 * delimiters (\r, \n, :, space).  Enabled at compile time when the
 * translation unit is built with -msse4.2 (or equivalent).
 *
 * Fallback: plain scalar byte-by-byte scan, always compiled in.
 *
 * Technique adapted from picohttpparser (Kazuho Oku, MIT licence).
 * We implement the same SIMD ideas independently.
 *
 * Compile:
 *   # x86-64 — enables SSE4.2 fast path:
 *   cc -std=gnu11 -msse4.2 -O2 march_http_parse_simd.c
 *
 *   # ARM64 / other — uses scalar fallback, -msse4.2 is harmless:
 *   cc -std=gnu11 -O2 march_http_parse_simd.c
 */

#include "march_http_parse_simd.h"

#include <string.h>
#include <stdlib.h>

/* ── SSE4.2 availability ─────────────────────────────────────────────── */

#if defined(__SSE4_2__)
#  include <nmmintrin.h>   /* _mm_cmpestri, _mm_loadu_si128, etc. */
#  define HAVE_SSE42 1
#else
#  define HAVE_SSE42 0
#endif

int march_http_simd_available(void) {
    return HAVE_SSE42;
}

/* ── Delimiter sets ──────────────────────────────────────────────────── */

/* Chars that end the HTTP method field: space only. */
#define TOKEN_METHOD_END ' '
/* Chars that end the URI / path field: space only. */
#define TOKEN_PATH_END   ' '

/* ── Scalar helpers ──────────────────────────────────────────────────── */

/* Find the next occurrence of ch in s[0..len).
 * Returns pointer to found char, or NULL if not found. */
static inline const char *scalar_find_ch(const char *s, size_t len, char ch) {
    for (size_t i = 0; i < len; i++) {
        if (s[i] == ch) return s + i;
    }
    return NULL;
}

/* Find the next occurrence of \r\n in s[0..len).
 * Returns pointer to the \r, or NULL if not found. */
static const char *scalar_find_crlf(const char *s, size_t len) {
    if (len < 2) return NULL;
    for (size_t i = 0; i + 1 < len; i++) {
        if (s[i] == '\r' && s[i+1] == '\n') return s + i;
    }
    return NULL;
}

/* Find the next ':' or '\r' in s[0..len), used for header name scanning. */
static const char *scalar_find_colon_or_cr(const char *s, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if (s[i] == ':' || s[i] == '\r') return s + i;
    }
    return NULL;
}

/* ── SIMD helpers (x86-64 SSE4.2 only) ──────────────────────────────── */

#if HAVE_SSE42

/* Delimiter set for header scanning: CR, LF, colon, space.
 * PCMPESTRI with _SIDD_CMP_EQUAL_ANY returns the index of the first
 * byte in the 16-byte chunk that matches any of these 4 characters. */
static const char SIMD_DELIMITERS[16] = {
    '\r', '\n', ':', ' ', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
};
#define SIMD_DELIM_COUNT 4

/* Find the first delimiter byte in s[0..len), processing 16 bytes at a time.
 * Returns pointer to first delimiter found, or s+len if none in range. */
__attribute__((target("sse4.2")))
static const char *simd_find_delimiter(const char *s, size_t len) {
    __m128i delims = _mm_loadu_si128((const __m128i *)SIMD_DELIMITERS);

    size_t i = 0;
    /* Process 16-byte chunks with PCMPESTRI */
    while (i + 16 <= len) {
        __m128i chunk = _mm_loadu_si128((const __m128i *)(s + i));
        int idx = _mm_cmpestri(delims, SIMD_DELIM_COUNT,
                               chunk, 16,
                               _SIDD_UBYTE_OPS | _SIDD_CMP_EQUAL_ANY |
                               _SIDD_LEAST_SIGNIFICANT);
        if (idx < 16) return s + i + idx;
        i += 16;
    }
    /* Scalar tail */
    for (; i < len; i++) {
        char c = s[i];
        if (c == '\r' || c == '\n' || c == ':' || c == ' ')
            return s + i;
    }
    return s + len;
}

/* Find CR in s[0..len) using SIMD (for end-of-line scanning). */
__attribute__((target("sse4.2")))
static const char *simd_find_cr(const char *s, size_t len) {
    /* Delimiter set: just \r repeated to fill 4 slots */
    static const char CR_SET[16] = {
        '\r', '\r', '\r', '\r', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    };
    __m128i delims = _mm_loadu_si128((const __m128i *)CR_SET);

    size_t i = 0;
    while (i + 16 <= len) {
        __m128i chunk = _mm_loadu_si128((const __m128i *)(s + i));
        int idx = _mm_cmpestri(delims, 4, chunk, 16,
                               _SIDD_UBYTE_OPS | _SIDD_CMP_EQUAL_ANY |
                               _SIDD_LEAST_SIGNIFICANT);
        if (idx < 16) return s + i + idx;
        i += 16;
    }
    for (; i < len; i++) {
        if (s[i] == '\r') return s + i;
    }
    return NULL;
}

/* Find space in s[0..len) using SIMD (for method / path end). */
__attribute__((target("sse4.2")))
static const char *simd_find_space(const char *s, size_t len) {
    static const char SP_SET[16] = {
        ' ', ' ', ' ', ' ', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    };
    __m128i delims = _mm_loadu_si128((const __m128i *)SP_SET);

    size_t i = 0;
    while (i + 16 <= len) {
        __m128i chunk = _mm_loadu_si128((const __m128i *)(s + i));
        int idx = _mm_cmpestri(delims, 4, chunk, 16,
                               _SIDD_UBYTE_OPS | _SIDD_CMP_EQUAL_ANY |
                               _SIDD_LEAST_SIGNIFICANT);
        if (idx < 16) return s + i + idx;
        i += 16;
    }
    for (; i < len; i++) {
        if (s[i] == ' ') return s + i;
    }
    return NULL;
}

/* Find colon or CR in s[0..len) using SIMD (header name end). */
__attribute__((target("sse4.2")))
static const char *simd_find_colon_or_cr(const char *s, size_t len) {
    static const char COLON_CR[16] = {
        ':', '\r', ':', '\r', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    };
    __m128i delims = _mm_loadu_si128((const __m128i *)COLON_CR);

    size_t i = 0;
    while (i + 16 <= len) {
        __m128i chunk = _mm_loadu_si128((const __m128i *)(s + i));
        int idx = _mm_cmpestri(delims, 4, chunk, 16,
                               _SIDD_UBYTE_OPS | _SIDD_CMP_EQUAL_ANY |
                               _SIDD_LEAST_SIGNIFICANT);
        if (idx < 16) return s + i + idx;
        i += 16;
    }
    for (; i < len; i++) {
        if (s[i] == ':' || s[i] == '\r') return s + i;
    }
    return NULL;
}

#endif /* HAVE_SSE42 */

/* ── Unified dispatch wrappers ───────────────────────────────────────── */
/* These call the SIMD version when available, scalar otherwise. */

static inline const char *find_space(const char *s, size_t len) {
#if HAVE_SSE42
    return simd_find_space(s, len);
#else
    return scalar_find_ch(s, len, ' ');
#endif
}

static inline const char *find_crlf(const char *s, size_t len) {
#if HAVE_SSE42
    /* Use simd_find_cr then verify the LF follows */
    const char *cr = simd_find_cr(s, len);
    if (!cr) return NULL;
    size_t remaining = (size_t)(s + len - cr);
    /* Walk from cr position looking for \r\n */
    for (size_t i = 0; i + 1 < remaining; i++) {
        if (cr[i] == '\r' && cr[i+1] == '\n') return cr + i;
        /* Not a CRLF at this \r; skip and let scalar handle rest */
    }
    return NULL;
#else
    return scalar_find_crlf(s, len);
#endif
}

static inline const char *find_colon_or_cr(const char *s, size_t len) {
#if HAVE_SSE42
    return simd_find_colon_or_cr(s, len);
#else
    return scalar_find_colon_or_cr(s, len);
#endif
}

/* ── Token validation helpers ────────────────────────────────────────── */

/* Check that the method string contains only valid HTTP token chars.
 * We accept A-Z and a-z (some extensions use lowercase). */
static inline int valid_method(const char *m, size_t len) {
    if (len == 0 || len > 16) return 0;
    for (size_t i = 0; i < len; i++) {
        char c = m[i];
        /* Standard HTTP methods are uppercase alpha; also allow lowercase */
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
              c == '_' || c == '-'))
            return 0;
    }
    return 1;
}

/* Case-insensitive match of a header name against a lowercase literal. */
static int name_is(const march_http_header_t *h, const char *lit, size_t n) {
    if (h->name_len != n) return 0;
    for (size_t i = 0; i < n; i++) {
        char c = h->name[i];
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
        if (c != lit[i]) return 0;
    }
    return 1;
}

/* Case-insensitive match of s[0..n) against a lowercase literal. */
static int token_is(const char *s, size_t n, const char *lit, size_t lit_n) {
    if (n != lit_n) return 0;
    for (size_t i = 0; i < n; i++) {
        char c = s[i];
        if (c >= 'A' && c <= 'Z') c = (char)(c - 'A' + 'a');
        if (c != lit[i]) return 0;
    }
    return 1;
}

/* The transfer codings of a request, read from every Transfer-Encoding
 * field in order as one comma-separated list (RFC 9110 §5.3).  0 when the
 * list is exactly "chunked"; MARCH_HTTP_PARSE_UNSUPPORTED when chunked is
 * the final coding behind codings this server does not decode (501, §6.1);
 * MARCH_HTTP_PARSE_BAD when the final coding is not chunked, since the body
 * length then cannot be known (§6.3), when chunked appears twice (§7.1), or
 * when the list holds no coding at all. */
static int transfer_codings(const march_http_request_t *req) {
    size_t codings = 0, chunked = 0;
    int last_chunked = 0;
    for (size_t i = 0; i < req->num_headers; i++) {
        const march_http_header_t *h = &req->headers[i];
        if (h->name_len != 17 || !name_is(h, "transfer-encoding", 17)) continue;
        const char *v = h->value, *end = h->value + h->value_len;
        while (v <= end) {
            const char *comma = memchr(v, ',', (size_t)(end - v));
            const char *e = comma ? comma : end;
            const char *a = v, *b = e;
            while (a < b && (*a == ' ' || *a == '\t')) a++;
            while (b > a && (b[-1] == ' ' || b[-1] == '\t')) b--;
            if (a < b) {   /* empty list elements are allowed and ignored */
                /* the coding's name, before any parameters */
                const char *n = a;
                while (n < b && *n != ';' && *n != ' ' && *n != '\t') n++;
                if (!march_http_name_ok(a, (size_t)(n - a))) return MARCH_HTTP_PARSE_BAD;
                codings++;
                last_chunked = n == b && token_is(a, (size_t)(n - a), "chunked", 7);
                if (last_chunked) chunked++;
            }
            if (!comma) break;
            v = comma + 1;
        }
    }
    if (codings == 0 || !last_chunked || chunked > 1) return MARCH_HTTP_PARSE_BAD;
    return codings == 1 ? 0 : MARCH_HTTP_PARSE_UNSUPPORTED;
}

/* Message framing and Host, after the header section has parsed (RFC 9112
 * §6.1, §6.3, §3.2).  Sets req->content_length.  A request whose length a
 * proxy in front could read differently is refused, never guessed at:
 * that is how one client's bytes get served as another client's request. */
static int check_framing(march_http_request_t *req) {
    const march_http_header_t *cl = NULL;
    int has_te = 0, hosts = 0;
    req->content_length = 0;
    req->body_chunked   = 0;
    for (size_t i = 0; i < req->num_headers; i++) {
        const march_http_header_t *h = &req->headers[i];
        switch (h->name_len) {
        case 4:
            if (name_is(h, "host", 4)) hosts++;
            break;
        case 14:
            if (name_is(h, "content-length", 14)) {
                /* 1*DIGIT, and the same value every time it appears. */
                if (h->value_len == 0 || h->value_len > 18) return MARCH_HTTP_PARSE_BAD;
                for (size_t j = 0; j < h->value_len; j++)
                    if (h->value[j] < '0' || h->value[j] > '9') return MARCH_HTTP_PARSE_BAD;
                if (cl && (cl->value_len != h->value_len ||
                           memcmp(cl->value, h->value, h->value_len) != 0))
                    return MARCH_HTTP_PARSE_BAD;
                cl = h;
            }
            break;
        case 17:
            if (name_is(h, "transfer-encoding", 17)) has_te = 1;
            break;
        default:
            break;
        }
    }
    /* RFC 9112 §3.2: an HTTP/1.1 request carries exactly one Host. */
    if (req->minor_version == 1 && hosts != 1) return MARCH_HTTP_PARSE_BAD;
    if (hosts > 1) return MARCH_HTTP_PARSE_BAD;
    if (has_te) {
        /* §6.3: both framings at once is a smuggling attempt; §6.1: HTTP/1.0
         * has no transfer codings. */
        if (cl || req->minor_version == 0) return MARCH_HTTP_PARSE_BAD;
        int te = transfer_codings(req);
        if (te < 0) return te;
        req->body_chunked = 1;
    }
    if (cl) {
        size_t v = 0;
        for (size_t j = 0; j < cl->value_len; j++) v = v * 10 + (size_t)(cl->value[j] - '0');
        req->content_length = v;
    }
    return 0;
}

/* ── Core parser ─────────────────────────────────────────────────────── */

int march_http_parse_request_simd(const char *buf, size_t len,
                                   march_http_request_t *req) {
    if (!buf || !req || len == 0) return -1;

    const char *p   = buf;
    const char *end = buf + len;

#define REMAINING()  ((size_t)(end - p))
#define ADVANCE(n)   do { p += (n); } while (0)
#define NEED(n)      do { if (REMAINING() < (size_t)(n)) return 0; } while (0)

    /* ── Request line: METHOD SP path SP HTTP/1.x CRLF ── */

    /* Find end of method */
    const char *sp = find_space(p, REMAINING());
    if (!sp) {
        /* No space yet — incomplete if buffer might grow */
        return 0;
    }
    req->method     = p;
    req->method_len = (size_t)(sp - p);
    if (!valid_method(req->method, req->method_len)) return -1;

    ADVANCE(req->method_len + 1); /* skip method + space */

    /* Find end of path (next space) */
    sp = find_space(p, REMAINING());
    if (!sp) return 0; /* incomplete */

    req->path     = p;
    req->path_len = (size_t)(sp - p);
    if (req->path_len == 0) return -1; /* empty path */
    /* RFC 9112 §3.2: no whitespace or control characters in the target. */
    for (size_t i = 0; i < req->path_len; i++) {
        unsigned char c = (unsigned char)req->path[i];
        if (c <= 0x20 || c == 0x7f) return -1;
    }

    ADVANCE(req->path_len + 1); /* skip path + space */

    /* Parse HTTP version: "HTTP/1.x" */
    NEED(8);
    if (p[0] != 'H' || p[1] != 'T' || p[2] != 'T' || p[3] != 'P' ||
        p[4] != '/' || p[5] != '1' || p[6] != '.') {
        return -1;
    }
    if (p[7] == '0') {
        req->minor_version = 0;
    } else if (p[7] == '1') {
        req->minor_version = 1;
    } else {
        return -1;
    }
    ADVANCE(8); /* past "HTTP/1.x" */

    /* Expect CRLF after version */
    NEED(2);
    if (p[0] != '\r' || p[1] != '\n') return -1;
    ADVANCE(2);

    /* ── Headers ── */
    req->num_headers = 0;

    for (;;) {
        /* Check for end-of-headers blank line */
        NEED(2);
        if (p[0] == '\r' && p[1] == '\n') {
            ADVANCE(2);
            break; /* end of headers */
        }

        if (req->num_headers >= MARCH_HTTP_MAX_HEADERS) return -1;

        march_http_header_t *hdr = &req->headers[req->num_headers];

        /* Header name: up to ':' */
        const char *colon = find_colon_or_cr(p, REMAINING());
        if (!colon) return 0; /* incomplete */
        if (*colon == '\r') return -1; /* no colon on this line */
        if (colon == p) return -1; /* empty name */

        hdr->name     = p;
        hdr->name_len = (size_t)(colon - p);
        /* RFC 9112 §5.1: a name is 1*tchar, with no whitespace before the
         * colon.  This also refuses obsolete line folding (a line that
         * starts with whitespace, RFC 9112 §5.2). */
        if (!march_http_name_ok(hdr->name, hdr->name_len)) return -1;
        ADVANCE(hdr->name_len + 1); /* skip name + ':' */

        /* Skip optional leading whitespace in value */
        while (REMAINING() > 0 && (*p == ' ' || *p == '\t')) ADVANCE(1);

        /* Header value: up to CRLF */
        const char *crlf = find_crlf(p, REMAINING());
        if (!crlf) return 0; /* incomplete */

        /* Trim trailing whitespace from value */
        const char *val_end = crlf;
        while (val_end > p && (val_end[-1] == ' ' || val_end[-1] == '\t'))
            val_end--;

        hdr->value     = p;
        hdr->value_len = (size_t)(val_end - p);
        /* RFC 9110 §5.5: no control characters (a bare CR or LF included)
         * in a value. */
        if (!march_http_value_ok(hdr->value, hdr->value_len)) return -1;
        ADVANCE((size_t)(crlf - p) + 2); /* skip value + CRLF */

        req->num_headers++;
    }

    req->header_end = (size_t)(p - buf);

    int framing = check_framing(req);
    if (framing < 0) return framing;

#undef REMAINING
#undef ADVANCE
#undef NEED

    return (int)req->header_end;
}

/* ── Chunked request bodies (RFC 9112 §7.1) ─────────────────────────── */

static int hex_digit(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

/* The line of b[0..len) that starts at pos: 1 with *cr at its CR when the
 * whole line and its CRLF are there, 0 when it is not complete yet, and
 * MARCH_HTTP_PARSE_BAD for a bare LF, or a CR that is not followed by LF:
 * a line ends at CRLF and nowhere else, or a proxy in front could split
 * the body differently. */
static int chunk_line(const char *b, size_t len, size_t pos, size_t *cr) {
    for (size_t i = pos; i < len; i++) {
        if (b[i] == '\n') return MARCH_HTTP_PARSE_BAD;
        if (b[i] == '\r') {
            if (i + 1 >= len) return 0;
            if (b[i + 1] != '\n') return MARCH_HTTP_PARSE_BAD;
            *cr = i;
            return 1;
        }
    }
    return 0;
}

/* Validate the chunked body at b[0..len), without changing it (the same
 * bytes may be parsed again: a probe for a complete request comes before
 * the parse that serves it).
 *
 *   chunked-body = *chunk last-chunk trailer-section CRLF
 *   chunk        = chunk-size [ chunk-ext ] CRLF chunk-data CRLF
 *   chunk-size   = 1*HEXDIG            (at most 16 digits here)
 *   chunk-ext    = *( BWS ";" BWS ext-name [ BWS "=" BWS ext-val ] )
 *
 * Extensions are skipped (only checked for control characters) and trailer
 * fields are checked like header fields and dropped.  Returns 1 with *wire
 * (bytes the body takes) and *decoded (bytes of chunk data), 0 when it is
 * not complete yet, MARCH_HTTP_PARSE_BAD when it is malformed. */
static int chunked_scan(const char *b, size_t len, size_t *wire, size_t *decoded) {
    size_t pos = 0, total = 0, cr = 0;
    for (;;) {
        int r = chunk_line(b, len, pos, &cr);
        if (r <= 0) return r;
        size_t i = pos, size = 0, digits = 0;
        int d;
        while (i < cr && (d = hex_digit(b[i])) >= 0) {
            if (digits == 16) return MARCH_HTTP_PARSE_BAD;   /* past 64 bits */
            size = size * 16 + (size_t)d;
            digits++;
            i++;
        }
        if (digits == 0) return MARCH_HTTP_PARSE_BAD;
        if (i < cr) {
            /* BWS ";" ... : whatever follows the size is an extension */
            while (i < cr && (b[i] == ' ' || b[i] == '\t')) i++;
            if (i == cr || b[i] != ';') return MARCH_HTTP_PARSE_BAD;
            if (!march_http_value_ok(b + i, cr - i)) return MARCH_HTTP_PARSE_BAD;
        }
        pos = cr + 2;
        if (size == 0) break;                    /* last-chunk */
        if (size > len - pos) return 0;          /* data not all here yet */
        size_t after = pos + size;
        if (after < len && b[after] != '\r') return MARCH_HTTP_PARSE_BAD;
        if (after + 1 < len && b[after + 1] != '\n') return MARCH_HTTP_PARSE_BAD;
        if (after + 2 > len) return 0;
        total += size;
        pos = after + 2;
    }
    /* trailer-section CRLF */
    for (;;) {
        int r = chunk_line(b, len, pos, &cr);
        if (r <= 0) return r;
        if (cr == pos) { pos += 2; break; }
        const char *line = b + pos;
        const char *colon = memchr(line, ':', cr - pos);
        if (!colon) return MARCH_HTTP_PARSE_BAD;
        const char *v = colon + 1, *ve = b + cr;
        while (v < ve && (*v == ' ' || *v == '\t')) v++;
        while (ve > v && (ve[-1] == ' ' || ve[-1] == '\t')) ve--;
        if (!march_http_field_ok(line, (size_t)(colon - line), v, (size_t)(ve - v)))
            return MARCH_HTTP_PARSE_BAD;
        pos = cr + 2;
    }
    *wire    = pos;
    *decoded = total;
    return 1;
}

void march_http_body_copy(const march_http_request_t *req, char *dst) {
    if (!req->body_chunked) {
        if (req->body && req->body_len > 0) memcpy(dst, req->body, req->body_len);
        return;
    }
    /* chunked_scan has already accepted these bytes. */
    const char *b = req->body;
    size_t pos = 0, out = 0;
    for (;;) {
        size_t size = 0;
        int d;
        while ((d = hex_digit(b[pos])) >= 0) { size = size * 16 + (size_t)d; pos++; }
        const char *cr = memchr(b + pos, '\r', req->body_wire_len - pos);
        pos = (size_t)(cr - b) + 2;
        if (size == 0) return;
        memcpy(dst + out, b + pos, size);
        out += size;
        pos += size + 2;
    }
}

/* ── Pipelined request parser ────────────────────────────────────────── */

int march_http_parse_pipelined(const char *buf, size_t len,
                                march_http_request_t *reqs, int max_reqs,
                                size_t *consumed) {
    *consumed = 0;
    int count = 0;

    while (count < max_reqs && *consumed < len) {
        march_http_request_t *req = &reqs[count];
        const char *cur = buf + *consumed;
        size_t remaining = len - *consumed;

        /* RFC 9112 §2.2: ignore empty lines before a request line (some
         * clients send a CRLF after a POST body).  They are consumed with
         * the request that follows them. */
        size_t skip = 0;
        while (remaining - skip >= 2 && cur[skip] == '\r' && cur[skip + 1] == '\n' && skip < 8)
            skip += 2;
        if (remaining - skip < 2 && remaining > skip && cur[skip] == '\r') break;
        if (skip == remaining) break;   /* only empty lines so far */

        int result = march_http_parse_request_simd(cur + skip, remaining - skip, req);
        if (result < 0) {
            /* Invalid: report it when it is at the front; behind valid
             * requests, stop the batch here and report it next call. */
            if (count == 0) return result;
            break;
        }
        if (result == 0) break;   /* incomplete */

        /* [result] == header_end (bytes for request line + headers, relative
         * to cur).  Attach the body: Content-Length bytes following the
         * headers, or a chunked body through its last chunk and trailers.
         * If the full body has not arrived yet, treat the whole request as
         * incomplete and wait for more data — otherwise the body bytes would
         * be left in the buffer and mis-parsed as the next request,
         * desyncing keep-alive. */
        const char *body_at = cur + skip + (size_t)result;
        size_t      avail   = remaining - skip - (size_t)result;
        size_t      wire, body_len;
        if (req->body_chunked) {
            int c = chunked_scan(body_at, avail, &wire, &body_len);
            if (c < 0) {
                if (count == 0) return c;
                break;
            }
            if (c == 0) break;          /* body not fully received yet */
        } else {
            body_len = wire = req->content_length;
            if (wire > avail) break;    /* body not fully received yet */
        }
        size_t total = skip + (size_t)result + wire;
        req->body          = wire > 0 ? body_at : NULL;
        req->body_len      = body_len;
        req->body_wire_len = wire;

        /* All req pointers already point into buf (cur is a slice of buf). */
        *consumed += total;
        count++;
    }

    return count;
}
