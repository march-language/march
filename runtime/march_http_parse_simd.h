/* runtime/march_http_parse_simd.h — SIMD-accelerated HTTP/1.x request parser.
 *
 * Provides a standalone C API for parsing HTTP/1.x requests from a flat
 * buffer.  On x86-64 with SSE4.2 the fast path uses PCMPESTRI to scan
 * 16 bytes per cycle; on AArch64 it uses NEON compares, 16 bytes per
 * iteration; elsewhere the scalar fallback is used automatically.
 *
 * The API is independent of the March runtime heap — callers receive
 * pointers into the *input buffer* (zero-copy) rather than march_string
 * objects.  march_http.c wraps this into March heap values.
 */
#pragma once

#include <stddef.h>
#include <stdint.h>

/* Maximum number of headers we will parse per request. */
#define MARCH_HTTP_MAX_HEADERS 64

/* One HTTP header name/value pair.
 * Both pointers point into the original input buffer — no allocation. */
typedef struct {
    const char *name;
    size_t      name_len;
    const char *value;
    size_t      value_len;
} march_http_header_t;

/* Parsed HTTP/1.x request.
 * All string fields are slices into the caller-owned input buffer.
 * The struct does NOT own any memory. */
typedef struct {
    const char *method;       /* e.g. "GET", "POST" */
    size_t      method_len;
    const char *path;         /* request-target (URI path + query) */
    size_t      path_len;
    int         minor_version; /* 0 = HTTP/1.0, 1 = HTTP/1.1 */

    march_http_header_t headers[MARCH_HTTP_MAX_HEADERS];
    size_t num_headers;

    /* Offset past the header section (start of the body, if any).
     * Set to the number of bytes consumed to parse the request line +
     * all headers + the final \r\n\r\n terminator. */
    size_t header_end;

    /* Request body, set by march_http_parse_pipelined.  [body] points into
     * the caller-owned input buffer at the first body byte; NULL/0 when
     * there is no body.  [body_len] is the length of the body as the
     * application sees it, [body_wire_len] the bytes it takes in the buffer.
     * For a Content-Length body the two are equal and [body] is the body
     * itself.  For a chunked body ([body_chunked] = 1) [body] still holds the
     * chunk framing, extensions and trailers: read it with
     * march_http_body_copy, never by slicing body/body_len. */
    const char *body;
    size_t      body_len;
    size_t      body_wire_len;
    int         body_chunked;   /* set by march_http_parse_request_simd */

    /* The request's Content-Length (0 when absent), validated by
     * march_http_parse_request_simd: digits only, and every Content-Length
     * header carries the same value. */
    size_t      content_length;
} march_http_request_t;

/* Negative results of the parsers below.  A request that fails to parse is
 * answered and the connection closed: MARCH_HTTP_PARSE_BAD with 400 Bad
 * Request, MARCH_HTTP_PARSE_UNSUPPORTED (a transfer coding besides
 * chunked, such as "gzip, chunked") with 501 Not Implemented (RFC 9112
 * §6.1). */
#define MARCH_HTTP_PARSE_BAD          (-1)
#define MARCH_HTTP_PARSE_UNSUPPORTED  (-2)

/* ── Field syntax (RFC 9110 §5.1, §5.5) ─────────────────────────────── */

/* tchar: the characters of a field name (and of a method). */
static inline int march_http_is_tchar(unsigned char c) {
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))
        return 1;
    switch (c) {
    case '!': case '#': case '$': case '%': case '&': case '\'': case '*':
    case '+': case '-': case '.': case '^': case '_': case '`': case '|':
    case '~':
        return 1;
    default:
        return 0;
    }
}

/* A field name: 1*tchar. */
static inline int march_http_name_ok(const char *s, size_t n) {
    if (n == 0) return 0;
    for (size_t i = 0; i < n; i++)
        if (!march_http_is_tchar((unsigned char)s[i])) return 0;
    return 1;
}

/* A field value: no control characters but HTAB, and no DEL.  This is what
 * keeps a bare CR or LF out, so a value can never end its line early (on
 * the way in, a smuggled header; on the way out, a split response).
 * Branch-free so the compiler can vectorise it. */
static inline int march_http_value_ok(const char *s, size_t n) {
    unsigned bad = 0;
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        bad |= (unsigned)((c < 0x20) & (c != '\t'));
        bad |= (unsigned)(c == 0x7f);
    }
    return bad == 0;
}

static inline int march_http_field_ok(const char *name, size_t name_len,
                                      const char *value, size_t value_len) {
    return march_http_name_ok(name, name_len) &&
           march_http_value_ok(value, value_len);
}

/* ── Single-request API ──────────────────────────────────────────────── */

/* Parse one HTTP/1.x request from buf[0..len).
 *
 * Returns:
 *   > 0   Number of bytes consumed (= req->header_end).  req is fully
 *          populated.  The body, if any, begins at buf + return_value.
 *   0     Incomplete request — need more data.  req is unmodified.
 *  -1     MARCH_HTTP_PARSE_BAD: malformed request line or headers, or
 *          framing a server must reject (RFC 9112): a bad or conflicting
 *          Content-Length, Transfer-Encoding beside Content-Length or on
 *          HTTP/1.0, a Transfer-Encoding whose final coding is not chunked
 *          or that applies chunked twice, or an HTTP/1.1 request without
 *          exactly one Host.
 *  -2     MARCH_HTTP_PARSE_UNSUPPORTED: a transfer coding before chunked
 *          (this server decodes chunked only).
 *
 * This parses the head only: a chunked body is validated by
 * march_http_parse_pipelined.
 *
 * On success, all string fields in req point into buf.  buf must remain
 * valid for as long as req is used. */
int march_http_parse_request_simd(const char *buf, size_t len,
                                   march_http_request_t *req);

/* ── Pipelined-request API ───────────────────────────────────────────── */

/* Parse up to max_reqs pipelined HTTP/1.x requests from buf[0..len).
 *
 * Each request is parsed sequentially; parsing stops when one of:
 *   - max_reqs requests have been filled, or
 *   - the buffer is exhausted / incomplete, or
 *   - a parse error occurs.
 *
 * Returns the number of fully-parsed requests stored in reqs[].
 * *consumed is set to the total number of bytes consumed across all
 * parsed requests (the caller should advance its buffer by this amount).
 *
 * A return value of 0 with *consumed == 0 means either the buffer is
 * empty, incomplete, or malformed.  Distinguish incomplete from error
 * by checking the single-request API on the remaining data. */
int march_http_parse_pipelined(const char *buf, size_t len,
                                march_http_request_t *reqs, int max_reqs,
                                size_t *consumed);

/* ── Utility ─────────────────────────────────────────────────────────── */

/* Returns 1 if the compiled binary has a SIMD fast path (SSE4.2 or NEON),
 * 0 if running on scalar-only fallback.  Useful for benchmarks / logging. */
int march_http_simd_available(void);

/* Copy the body of a request returned by march_http_parse_pipelined into
 * dst, which has room for req->body_len bytes: a Content-Length body as is,
 * a chunked body decoded (the chunk data only, without sizes, extensions or
 * trailers). */
void march_http_body_copy(const march_http_request_t *req, char *dst);
