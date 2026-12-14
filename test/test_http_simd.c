/* test/test_http_simd.c — C tests for SIMD HTTP parser.
 *
 * Compile and run:
 *   cc -std=gnu11 -Wall -Wextra -I../runtime -msse4.2 \
 *      test_http_simd.c ../runtime/march_http_parse_simd.c -o test_http_simd
 *   ./test_http_simd
 *
 * On ARM64 drop -msse4.2; the NEON path is used automatically.
 * Also link test_http_simd_scalar.c (the parser with SIMD forced off),
 * which the differential test compares against.
 */

#include "march_http_parse_simd.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>

/* ── Test harness ─────────────────────────────────────────────────────── */

static int g_total   = 0;
static int g_passed  = 0;
static int g_failed  = 0;

#define CHECK(cond)                                                     \
    do {                                                                \
        g_total++;                                                      \
        if (cond) {                                                     \
            g_passed++;                                                 \
        } else {                                                        \
            g_failed++;                                                 \
            fprintf(stderr, "FAIL [%s:%d] %s\n", __FILE__, __LINE__, #cond); \
        }                                                               \
    } while (0)

#define CHECK_STR_EQ(ptr, len, expected)                                \
    do {                                                                \
        size_t elen = strlen(expected);                                 \
        CHECK((len) == elen && memcmp((ptr), (expected), elen) == 0);  \
    } while (0)

/* ── Helpers ──────────────────────────────────────────────────────────── */

/* Find header by name (case-sensitive for simplicity in tests). */
static const march_http_header_t *
find_header(const march_http_request_t *req, const char *name) {
    size_t nlen = strlen(name);
    for (size_t i = 0; i < req->num_headers; i++) {
        if (req->headers[i].name_len == nlen &&
            memcmp(req->headers[i].name, name, nlen) == 0)
            return &req->headers[i];
    }
    return NULL;
}

/* ── Test cases ───────────────────────────────────────────────────────── */

/* 1. Minimal GET request */
static void test_get_minimal(void) {
    const char *req_str = "GET / HTTP/1.1\r\nHost: example.com\r\n\r\n";
    march_http_request_t req;

    int r = march_http_parse_request_simd(req_str, strlen(req_str), &req);
    CHECK(r > 0);
    CHECK_STR_EQ(req.method, req.method_len, "GET");
    CHECK_STR_EQ(req.path, req.path_len, "/");
    CHECK(req.minor_version == 1);
    CHECK(req.num_headers == 1);
    CHECK_STR_EQ(req.headers[0].name,  req.headers[0].name_len,  "Host");
    CHECK_STR_EQ(req.headers[0].value, req.headers[0].value_len, "example.com");
    CHECK((size_t)r == strlen(req_str));
}

/* 2. GET with longer path and multiple headers */
static void test_get_multi_headers(void) {
    const char *req_str =
        "GET /api/v1/users?page=1&limit=10 HTTP/1.1\r\n"
        "Host: api.example.com\r\n"
        "Accept: application/json\r\n"
        "Authorization: Bearer tok123\r\n"
        "Connection: keep-alive\r\n"
        "\r\n";

    march_http_request_t req;
    int r = march_http_parse_request_simd(req_str, strlen(req_str), &req);
    CHECK(r > 0);
    CHECK_STR_EQ(req.method, req.method_len, "GET");
    CHECK_STR_EQ(req.path, req.path_len, "/api/v1/users?page=1&limit=10");
    CHECK(req.minor_version == 1);
    CHECK(req.num_headers == 4);

    const march_http_header_t *auth = find_header(&req, "Authorization");
    CHECK(auth != NULL);
    if (auth) CHECK_STR_EQ(auth->value, auth->value_len, "Bearer tok123");

    const march_http_header_t *conn = find_header(&req, "Connection");
    CHECK(conn != NULL);
    if (conn) CHECK_STR_EQ(conn->value, conn->value_len, "keep-alive");
}

/* 3. POST request with body (parser only reads headers) */
static void test_post_with_body(void) {
    const char *req_str =
        "POST /login HTTP/1.1\r\n"
        "Host: example.com\r\n"
        "Content-Type: application/x-www-form-urlencoded\r\n"
        "Content-Length: 29\r\n"
        "\r\n"
        "username=admin&password=secret";

    march_http_request_t req;
    int r = march_http_parse_request_simd(req_str, strlen(req_str), &req);
    CHECK(r > 0);
    CHECK_STR_EQ(req.method, req.method_len, "POST");
    CHECK_STR_EQ(req.path, req.path_len, "/login");
    CHECK(req.num_headers == 3);

    /* header_end should point just before the body */
    const char *body_start = req_str + r;
    CHECK(memcmp(body_start, "username=admin", 14) == 0);

    const march_http_header_t *ct = find_header(&req, "Content-Type");
    CHECK(ct != NULL);
    if (ct) CHECK_STR_EQ(ct->value, ct->value_len,
                         "application/x-www-form-urlencoded");
}

/* 4. HTTP/1.0 request */
static void test_http10(void) {
    const char *req_str = "GET /index.html HTTP/1.0\r\n\r\n";
    march_http_request_t req;

    int r = march_http_parse_request_simd(req_str, strlen(req_str), &req);
    CHECK(r > 0);
    CHECK(req.minor_version == 0);
    CHECK(req.num_headers == 0);
}

/* 5. Various HTTP methods */
static void test_methods(void) {
    static const char *methods[] = {
        "DELETE", "PUT", "PATCH", "OPTIONS", "HEAD", NULL
    };
    for (int i = 0; methods[i]; i++) {
        char buf[256];
        snprintf(buf, sizeof(buf),
                 "%s /resource HTTP/1.1\r\nHost: x\r\n\r\n", methods[i]);
        march_http_request_t req;
        int r = march_http_parse_request_simd(buf, strlen(buf), &req);
        CHECK(r > 0);
        CHECK(req.method_len == strlen(methods[i]));
        CHECK(memcmp(req.method, methods[i], req.method_len) == 0);
    }
}

/* 6. Pipelined requests — two requests in one buffer */
static void test_pipelined_two(void) {
    const char *req_str =
        "GET /a HTTP/1.1\r\nHost: x\r\n\r\n"
        "GET /b HTTP/1.1\r\nHost: y\r\n\r\n";

    march_http_request_t reqs[8];
    size_t consumed = 0;
    int n = march_http_parse_pipelined(req_str, strlen(req_str),
                                        reqs, 8, &consumed);
    CHECK(n == 2);
    CHECK(consumed == strlen(req_str));
    CHECK_STR_EQ(reqs[0].path, reqs[0].path_len, "/a");
    CHECK_STR_EQ(reqs[1].path, reqs[1].path_len, "/b");
}

/* 7. Pipelined — max_reqs cap */
static void test_pipelined_cap(void) {
    const char *req_str =
        "GET /a HTTP/1.1\r\nHost: x\r\n\r\n"
        "GET /b HTTP/1.1\r\nHost: y\r\n\r\n"
        "GET /c HTTP/1.1\r\nHost: z\r\n\r\n";

    march_http_request_t reqs[2];
    size_t consumed = 0;
    int n = march_http_parse_pipelined(req_str, strlen(req_str),
                                        reqs, 2, &consumed);
    /* Only 2 parsed due to max_reqs=2 */
    CHECK(n == 2);
    CHECK_STR_EQ(reqs[0].path, reqs[0].path_len, "/a");
    CHECK_STR_EQ(reqs[1].path, reqs[1].path_len, "/b");
    /* consumed should be length of first two requests */
    size_t first_two = strlen("GET /a HTTP/1.1\r\nHost: x\r\n\r\n"
                              "GET /b HTTP/1.1\r\nHost: y\r\n\r\n");
    CHECK(consumed == first_two);
}

/* 8. Malformed input — bad HTTP version */
static void test_malformed_version(void) {
    const char *req_str = "GET / HTTP/2.0\r\nHost: x\r\n\r\n";
    march_http_request_t req;
    int r = march_http_parse_request_simd(req_str, strlen(req_str), &req);
    CHECK(r == -1);
}

/* 9. Malformed — invalid method (contains digit) */
static void test_malformed_method(void) {
    const char *req_str = "G3T / HTTP/1.1\r\nHost: x\r\n\r\n";
    march_http_request_t req;
    int r = march_http_parse_request_simd(req_str, strlen(req_str), &req);
    CHECK(r == -1);
}

/* 10. Malformed — missing path */
static void test_malformed_empty_path(void) {
    const char *req_str = "GET  HTTP/1.1\r\nHost: x\r\n\r\n";
    march_http_request_t req;
    int r = march_http_parse_request_simd(req_str, strlen(req_str), &req);
    /* Either -1 (error) or 0 (incomplete) — must not be positive */
    CHECK(r <= 0);
}

/* 11. Partial request — incomplete headers */
static void test_partial_headers(void) {
    /* Truncated mid-header, no \r\n\r\n yet */
    const char *req_str = "GET / HTTP/1.1\r\nHost: exam";
    march_http_request_t req;
    int r = march_http_parse_request_simd(req_str, strlen(req_str), &req);
    CHECK(r == 0);
}

/* 12. Partial request — truncated request line */
static void test_partial_request_line(void) {
    const char *req_str = "GET /path";
    march_http_request_t req;
    int r = march_http_parse_request_simd(req_str, strlen(req_str), &req);
    CHECK(r == 0);
}

/* 13. Empty input */
static void test_empty_input(void) {
    march_http_request_t req;
    int r = march_http_parse_request_simd("", 0, &req);
    CHECK(r == -1);
}

/* 14. NULL input */
static void test_null_input(void) {
    march_http_request_t req;
    int r = march_http_parse_request_simd(NULL, 0, &req);
    CHECK(r == -1);
}

/* 15. Header with leading/trailing whitespace trimming */
static void test_header_whitespace(void) {
    const char *req_str =
        "GET / HTTP/1.1\r\n"
        "X-Custom:   hello world   \r\n"
        "Host: x\r\n"
        "\r\n";
    march_http_request_t req;
    int r = march_http_parse_request_simd(req_str, strlen(req_str), &req);
    CHECK(r > 0);
    CHECK(req.num_headers == 2);
    /* Leading whitespace trimmed */
    CHECK_STR_EQ(req.headers[0].value, req.headers[0].value_len,
                 "hello world");
}

/* 16. Large request with many headers */
static void test_many_headers(void) {
    char buf[4096];
    int pos = snprintf(buf, sizeof(buf), "GET / HTTP/1.1\r\nHost: x\r\n");

    for (int i = 0; i < 20; i++) {
        pos += snprintf(buf + pos, sizeof(buf) - (size_t)pos,
                        "X-Header-%d: value%d\r\n", i, i);
    }
    pos += snprintf(buf + pos, sizeof(buf) - (size_t)pos, "\r\n");

    march_http_request_t req;
    int r = march_http_parse_request_simd(buf, (size_t)pos, &req);
    CHECK(r > 0);
    CHECK(req.num_headers == 21);
}

/* 17. SIMD availability report (informational, always passes) */
static void test_simd_available(void) {
    int avail = march_http_simd_available();
    printf("  [info] SIMD fast path (SSE4.2 / NEON): %s\n",
           avail ? "ENABLED" : "disabled (scalar fallback)");
    CHECK(1); /* always pass — just log */
}

/* 18. Pipelined empty buffer */
static void test_pipelined_empty(void) {
    march_http_request_t reqs[4];
    size_t consumed = 0;
    int n = march_http_parse_pipelined("", 0, reqs, 4, &consumed);
    CHECK(n == 0);
    CHECK(consumed == 0);
}

/* 19. Header limit enforcement */
static void test_header_limit(void) {
    char buf[8192];
    int pos = snprintf(buf, sizeof(buf), "GET / HTTP/1.1\r\n");
    /* Generate more than MARCH_HTTP_MAX_HEADERS headers */
    for (int i = 0; i < MARCH_HTTP_MAX_HEADERS + 5; i++) {
        pos += snprintf(buf + pos, sizeof(buf) - (size_t)pos,
                        "X-H-%d: v\r\n", i);
    }
    pos += snprintf(buf + pos, sizeof(buf) - (size_t)pos, "\r\n");

    march_http_request_t req;
    int r = march_http_parse_request_simd(buf, (size_t)pos, &req);
    /* Must either succeed (capping at MARCH_HTTP_MAX_HEADERS) or error */
    if (r > 0) {
        CHECK(req.num_headers == MARCH_HTTP_MAX_HEADERS);
    } else {
        CHECK(r == -1);
    }
}

/* 20. POST request to /plaintext with typical TechEmpower headers */
static void test_techempower_plaintext(void) {
    const char *req_str =
        "GET /plaintext HTTP/1.1\r\n"
        "Host: tfb-server\r\n"
        "Accept: text/plain,text/html;q=0.9,*/*;q=0.8\r\n"
        "Accept-Language: en-US,en;q=0.5\r\n"
        "Connection: keep-alive\r\n"
        "\r\n";

    march_http_request_t req;
    int r = march_http_parse_request_simd(req_str, strlen(req_str), &req);
    CHECK(r > 0);
    CHECK_STR_EQ(req.method, req.method_len, "GET");
    CHECK_STR_EQ(req.path, req.path_len, "/plaintext");
    CHECK(req.num_headers == 4);
    CHECK(req.minor_version == 1);
}

/* ── Chunked request bodies (RFC 9112 §7.1) ───────────────────────────── */

#define CHUNKED_HEAD "POST /up HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n"

/* Parse [s] as one buffer; return the count, with reqs/consumed filled. */
static int parse_all(const char *s, march_http_request_t *reqs, int max, size_t *consumed) {
    return march_http_parse_pipelined(s, strlen(s), reqs, max, consumed);
}

/* The decoded body of a parsed request, NUL-terminated, in a static buffer. */
static const char *decoded_body(const march_http_request_t *req) {
    static char out[4096];
    if (req->body_len >= sizeof out) return "<too long>";
    march_http_body_copy(req, out);
    out[req->body_len] = '\0';
    return out;
}

static void test_chunked_simple(void) {
    const char *s = CHUNKED_HEAD "5\r\nhello\r\n0\r\n\r\n";
    march_http_request_t reqs[2];
    size_t consumed = 0;
    int n = parse_all(s, reqs, 2, &consumed);
    CHECK(n == 1);
    CHECK(consumed == strlen(s));
    CHECK(reqs[0].body_chunked == 1);
    CHECK(reqs[0].body_len == 5);
    CHECK(strcmp(decoded_body(&reqs[0]), "hello") == 0);
}

static void test_chunked_empty(void) {
    const char *s = CHUNKED_HEAD "0\r\n\r\n";
    march_http_request_t reqs[2];
    size_t consumed = 0;
    CHECK(parse_all(s, reqs, 2, &consumed) == 1);
    CHECK(consumed == strlen(s));
    CHECK(reqs[0].body_len == 0);
    CHECK(strcmp(decoded_body(&reqs[0]), "") == 0);
}

/* Several chunks, hex sizes in both cases, extensions, a trailer. */
static void test_chunked_ext_trailer(void) {
    const char *s = CHUNKED_HEAD
        "3;foo=bar\r\nabc\r\n"
        "a ; q=\"x y\"\r\n0123456789\r\n"
        "B\r\nABCDEFGHIJK\r\n"
        "000\r\nX-Trailer: done\r\nX-Other: 2\r\n\r\n";
    march_http_request_t reqs[2];
    size_t consumed = 0;
    CHECK(parse_all(s, reqs, 2, &consumed) == 1);
    CHECK(consumed == strlen(s));
    CHECK(reqs[0].body_len == 24);
    CHECK(strcmp(decoded_body(&reqs[0]), "abc0123456789ABCDEFGHIJK") == 0);
}

/* Every proper prefix is incomplete, never an error and never a request. */
static void test_chunked_every_prefix(void) {
    const char *s = CHUNKED_HEAD "3;e=1\r\nabc\r\n2\r\nde\r\n0\r\nT: v\r\n\r\n";
    size_t len = strlen(s);
    for (size_t k = 1; k < len; k++) {
        march_http_request_t reqs[2];
        size_t consumed = 0;
        int n = march_http_parse_pipelined(s, k, reqs, 2, &consumed);
        CHECK(n == 0);
        CHECK(consumed == 0);
    }
}

/* A request pipelined after a chunked one is parsed as the next request. */
static void test_chunked_then_pipelined(void) {
    const char *s = CHUNKED_HEAD "2\r\n20\r\n0\r\n\r\n"
                    "GET /next HTTP/1.1\r\nHost: x\r\n\r\n";
    march_http_request_t reqs[4];
    size_t consumed = 0;
    CHECK(parse_all(s, reqs, 4, &consumed) == 2);
    CHECK(consumed == strlen(s));
    CHECK(strcmp(decoded_body(&reqs[0]), "20") == 0);
    CHECK_STR_EQ(reqs[1].path, reqs[1].path_len, "/next");
    CHECK(reqs[1].body_chunked == 0);
    CHECK(reqs[1].body_len == 0);
}

/* A chunk's data that itself looks like a request stays body. */
static void test_chunked_body_is_not_a_request(void) {
    const char *s = CHUNKED_HEAD "1f\r\nGET /evil HTTP/1.1\r\nHost: x\r\n\r\n\r\n0\r\n\r\n";
    march_http_request_t reqs[4];
    size_t consumed = 0;
    CHECK(parse_all(s, reqs, 4, &consumed) == 1);
    CHECK(consumed == strlen(s));
    CHECK(strcmp(decoded_body(&reqs[0]), "GET /evil HTTP/1.1\r\nHost: x\r\n\r\n") == 0);
}

static void test_chunked_malformed(void) {
    static const char *bodies[] = {
        "\r\n0\r\n\r\n",                        /* empty chunk size */
        "z\r\nabc\r\n0\r\n\r\n",                /* not hex */
        "-5\r\nhello\r\n0\r\n\r\n",             /* sign */
        " 5\r\nhello\r\n0\r\n\r\n",             /* leading whitespace */
        "5 \r\nhello\r\n0\r\n\r\n",             /* whitespace without an extension */
        "0x5\r\nhello\r\n0\r\n\r\n",            /* 0x prefix */
        "5\nhello\r\n0\r\n\r\n",                /* bare LF after the size */
        "5\rhello\r\n0\r\n\r\n",                /* bare CR after the size */
        "5\r\nhelloX\r\n0\r\n\r\n",             /* data longer than the size */
        "5\r\nhello\n0\r\n\r\n",                /* bare LF after the data */
        "5;a\x01=b\r\nhello\r\n0\r\n\r\n",      /* control character in an extension */
        "5;a\nb\r\nhello\r\n0\r\n\r\n",         /* bare LF in an extension */
        "10000000000000000\r\n",                /* 17 hex digits: overflow */
        "0\r\nbad trailer\r\n\r\n",             /* trailer without a colon */
        "0\r\nX-T : v\r\n\r\n",                 /* whitespace before a trailer's colon */
        "0\r\nX-T: a\x01b\r\n\r\n",             /* control character in a trailer */
        "0\r\n\n",                              /* bare LF ends the trailers */
        NULL
    };
    for (int i = 0; bodies[i]; i++) {
        char buf[512];
        snprintf(buf, sizeof buf, "%s%s", CHUNKED_HEAD, bodies[i]);
        march_http_request_t reqs[2];
        size_t consumed = 0;
        int n = parse_all(buf, reqs, 2, &consumed);
        if (n != MARCH_HTTP_PARSE_BAD)
            fprintf(stderr, "  chunked body %d (%s) gave %d\n", i, bodies[i], n);
        CHECK(n == MARCH_HTTP_PARSE_BAD);
    }
}

/* Valid requests ahead of a malformed chunked one are still returned. */
static void test_chunked_malformed_behind_valid(void) {
    const char *s = "GET /a HTTP/1.1\r\nHost: x\r\n\r\n" CHUNKED_HEAD "zz\r\n";
    march_http_request_t reqs[4];
    size_t consumed = 0;
    CHECK(parse_all(s, reqs, 4, &consumed) == 1);
    CHECK_STR_EQ(reqs[0].path, reqs[0].path_len, "/a");
}

/* Which Transfer-Encoding values decode, refuse, or are not implemented. */
static void test_transfer_encoding_values(void) {
    static const struct { const char *head; int want; } cases[] = {
        { "Transfer-Encoding: chunked\r\n",                  1 },
        { "Transfer-Encoding: Chunked\r\n",                  1 },
        { "Transfer-Encoding: CHUNKED \r\n",                 1 },
        { "Transfer-Encoding: gzip, chunked\r\n",            MARCH_HTTP_PARSE_UNSUPPORTED },
        /* chunked must be the final coding: otherwise the length is unknown
         * (RFC 9112 §6.3), so 400 rather than 501 */
        { "Transfer-Encoding: gzip\r\n",                     MARCH_HTTP_PARSE_BAD },
        { "Transfer-Encoding: identity\r\n",                 MARCH_HTTP_PARSE_BAD },
        { "Transfer-Encoding: chunked, gzip\r\n",            MARCH_HTTP_PARSE_BAD },
        /* chunked applied twice (RFC 9112 §7.1: MUST NOT) */
        { "Transfer-Encoding: chunked, chunked\r\n",         MARCH_HTTP_PARSE_BAD },
        { "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n", MARCH_HTTP_PARSE_BAD },
        { "Transfer-Encoding: chunked\r\nContent-Length: 5\r\n", MARCH_HTTP_PARSE_BAD },
        { "Transfer-Encoding: \r\n",                         MARCH_HTTP_PARSE_BAD },
        { "Transfer-Encoding: xchunked\r\n",                 MARCH_HTTP_PARSE_BAD },
        { "Transfer-Encoding: gzip,,chunked\r\n",           MARCH_HTTP_PARSE_UNSUPPORTED },
        { "Transfer-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n", MARCH_HTTP_PARSE_UNSUPPORTED },
        { NULL, 0 }
    };
    for (int i = 0; cases[i].head; i++) {
        char buf[512];
        snprintf(buf, sizeof buf, "POST /up HTTP/1.1\r\nHost: x\r\n%s\r\n5\r\nhello\r\n0\r\n\r\n",
                 cases[i].head);
        march_http_request_t reqs[2];
        size_t consumed = 0;
        int n = parse_all(buf, reqs, 2, &consumed);
        if (n != cases[i].want)
            fprintf(stderr, "  TE case %d (%s) gave %d, want %d\n", i, cases[i].head, n, cases[i].want);
        CHECK(n == cases[i].want);
        if (n == 1) CHECK(strcmp(decoded_body(&reqs[0]), "hello") == 0);
    }
}

/* A Content-Length body is copied as is by march_http_body_copy. */
static void test_body_copy_content_length(void) {
    const char *s = "POST /e HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nabc";
    march_http_request_t reqs[2];
    size_t consumed = 0;
    CHECK(parse_all(s, reqs, 2, &consumed) == 1);
    CHECK(reqs[0].body_chunked == 0);
    CHECK(strcmp(decoded_body(&reqs[0]), "abc") == 0);
}

/* ── main ──────────────────────────────────────────────────────────────── */

/* ── Differential test: SIMD scanners vs the scalar build ─────────────── */

int scalar_http_parse_request(const char *buf, size_t len,
                              march_http_request_t *req);
int scalar_http_parse_pipelined(const char *buf, size_t len,
                                march_http_request_t *reqs, int max_reqs,
                                size_t *consumed);

static uint64_t g_rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void) {
    g_rng ^= g_rng << 13; g_rng ^= g_rng >> 7; g_rng ^= g_rng << 17;
    return (uint32_t)(g_rng >> 11);
}

/* Field offsets relative to buf, so two parses of the same buffer compare. */
static int same_req(const char *buf, const march_http_request_t *a,
                    const march_http_request_t *b) {
#define OFF(p) ((p) ? (long)((p) - buf) : -1L)
    if (OFF(a->method) != OFF(b->method) || a->method_len != b->method_len) return 0;
    if (OFF(a->path) != OFF(b->path) || a->path_len != b->path_len) return 0;
    if (a->minor_version != b->minor_version) return 0;
    if (a->num_headers != b->num_headers || a->header_end != b->header_end) return 0;
    if (a->content_length != b->content_length) return 0;
    for (size_t i = 0; i < a->num_headers; i++) {
        const march_http_header_t *x = &a->headers[i], *y = &b->headers[i];
        if (OFF(x->name) != OFF(y->name) || x->name_len != y->name_len) return 0;
        if (OFF(x->value) != OFF(y->value) || x->value_len != y->value_len) return 0;
    }
#undef OFF
    return 1;
}

/* A run of n bytes from `filler`, with HTTP delimiters (and the odd lone
 * CR or LF) sprinkled in at delim_pct percent, so that matches land at
 * every position of a 16-byte chunk, in the tail, and across chunks. */
static size_t put_run(char *p, size_t n, const char *filler, unsigned delim_pct) {
    static const char delims[] = " :\r\n";
    size_t fl = strlen(filler);
    for (size_t i = 0; i < n; i++) {
        if (delim_pct && rnd() % 100 < delim_pct) p[i] = delims[rnd() % 4];
        else p[i] = filler[rnd() % fl];
    }
    return n;
}

#define TCHARS   "abcxyzABCXYZ0129-_.~!#$%&'*+^`|"
#define PCHARS   "abcxyzABC/0129-_.~%=&;,?#@!"
#define VCHARS   "abcxyzABC/0129-_.~%=&;,?#@!\t\x80\xff"

/* Writes one request of at most ~4.5 KB into buf.  Most are valid (with
 * a Host header, and sometimes a body); one in four has delimiters
 * scattered through every field. */
static size_t gen_request(char *buf) {
    static const char *methods[] = { "GET", "POST", "DELETE", "OPTIONS", "x", "G3T", "" };
    size_t n = 0;
    unsigned pct = rnd() % 4 == 0 ? 1 + rnd() % 12 : 0;
    n += (size_t)sprintf(buf + n, "%s /", methods[rnd() % 7]);
    n += put_run(buf + n, rnd() % 70, PCHARS, pct);
    char minor = rnd() % 8 ? '1' : '0';
    n += (size_t)sprintf(buf + n, " HTTP/1.%c\r\n", minor);
    int hdrs = (int)(rnd() % 20);
    int host_at = rnd() % 10 ? (int)(rnd() % (unsigned)(hdrs + 1)) : -1;
    size_t body = rnd() % 4 == 0 ? rnd() % 40 : 0;
    for (int h = 0; h <= hdrs; h++) {
        if (h == host_at) n += (size_t)sprintf(buf + n, "Host: example.com\r\n");
        if (h == hdrs) break;
        n += put_run(buf + n, 1 + rnd() % 24, TCHARS, pct / 2);
        buf[n++] = ':';
        for (size_t k = rnd() % 3; k > 0; k--) buf[n++] = rnd() % 2 ? ' ' : '\t';
        n += put_run(buf + n, rnd() % 200, VCHARS, pct);
        for (size_t k = rnd() % 2; k > 0; k--) buf[n++] = ' ';
        buf[n++] = '\r'; buf[n++] = '\n';
    }
    if (body) n += (size_t)sprintf(buf + n, "Content-Length: %zu\r\n", body);
    buf[n++] = '\r'; buf[n++] = '\n';
    n += put_run(buf + n, body, VCHARS, 0);
    return n;
}

static void test_simd_matches_scalar(void) {
    enum { CAP = 16384, ROUNDS = 300000 };
    static char storage[CAP + 64];
    static char tmp[CAP];
    long bad = 0, ok_full = 0, piped = 0;
    for (int r = 0; r < ROUNDS; r++) {
        size_t len = gen_request(tmp);
        /* Sometimes append more requests to exercise pipelining. */
        while (rnd() % 3 == 0 && len < 3000) len += gen_request(tmp + len);
        /* Sometimes truncate, to hit the incomplete paths and short tails. */
        if (rnd() % 3 == 0 && len > 0) len = rnd() % len;
        /* Vary alignment so loads straddle cache lines and buffer ends. */
        char *buf = storage + rnd() % 32;
        memcpy(buf, tmp, len);

        march_http_request_t a, b;
        memset(&a, 0, sizeof a); memset(&b, 0, sizeof b);
        int ra = march_http_parse_request_simd(buf, len, &a);
        int rb = scalar_http_parse_request(buf, len, &b);
        if (ra != rb || (ra > 0 && !same_req(buf, &a, &b))) {
            if (bad++ < 5) fprintf(stderr, "  single-request mismatch, round %d (simd %d, scalar %d)\n", r, ra, rb);
        }
        if (ra > 0) ok_full++;

        march_http_request_t pa[4], pb[4];
        size_t ca = 0, cb = 0;
        memset(pa, 0, sizeof pa); memset(pb, 0, sizeof pb);
        int na = march_http_parse_pipelined(buf, len, pa, 4, &ca);
        int nb = scalar_http_parse_pipelined(buf, len, pb, 4, &cb);
        int same = na == nb && ca == cb;
        for (int i = 0; same && i < na; i++)
            same = same_req(buf, &pa[i], &pb[i]) && pa[i].body_len == pb[i].body_len;
        if (na > 1) piped++;
        if (!same && bad++ < 5)
            fprintf(stderr, "  pipelined mismatch, round %d\n", r);
    }
    printf("  [info] differential: %d inputs, %ld parsed, %ld pipelined, %ld mismatches\n",
           ROUNDS, ok_full, piped, bad);
    CHECK(bad == 0);
    /* The generator must reach the success paths, not just errors. */
    CHECK(ok_full > ROUNDS / 4);
    CHECK(piped > ROUNDS / 50);
}

/* Every byte value at every offset of a 40-byte path, header name and
 * header value, so each byte is classified both inside a 16-byte SIMD
 * chunk and in the scalar tail.  Each case is also cut short at every
 * length, for the incomplete paths. */
static void test_simd_byte_classes(void) {
    long cases = 0, bad = 0;
    char buf[256];
    for (int field = 0; field < 3; field++) {
        for (int pos = 0; pos < 40; pos++) {
            for (int b = 0; b < 256; b++) {
                char run[40];
                memset(run, field == 1 ? 'n' : 'v', sizeof run);
                run[pos] = (char)b;
                static const char *pre[3] = {
                    "GET /", "GET / HTTP/1.1\r\nHost: h\r\n",
                    "GET / HTTP/1.1\r\nHost: h\r\nX: " };
                static const char *post[3] = {
                    " HTTP/1.1\r\nHost: h\r\n\r\n", ": v\r\n\r\n", "\r\n\r\n" };
                int n = 0;
                memcpy(buf + n, pre[field], strlen(pre[field]));   n += (int)strlen(pre[field]);
                memcpy(buf + n, run, sizeof run);                  n += (int)sizeof run;
                memcpy(buf + n, post[field], strlen(post[field])); n += (int)strlen(post[field]);
                for (int cut = n; cut >= 0; cut -= (cut > n - 4 ? 1 : 7)) {
                    march_http_request_t x, y;
                    memset(&x, 0, sizeof x); memset(&y, 0, sizeof y);
                    int rx = march_http_parse_request_simd(buf, (size_t)cut, &x);
                    int ry = scalar_http_parse_request(buf, (size_t)cut, &y);
                    cases++;
                    if (rx != ry || (rx > 0 && !same_req(buf, &x, &y))) {
                        if (bad++ < 5)
                            fprintf(stderr, "  byte-class mismatch: field %d pos %d byte 0x%02x cut %d (simd %d, scalar %d)\n",
                                    field, pos, b, cut, rx, ry);
                    }
                    if (cut == 0) break;
                }
            }
        }
    }
    printf("  [info] byte classes: %ld cases, %ld mismatches\n", cases, bad);
    CHECK(bad == 0);
}

int main(void) {
    printf("march_http_parse_simd tests\n");
    printf("============================\n");

    test_get_minimal();
    test_get_multi_headers();
    test_post_with_body();
    test_http10();
    test_methods();
    test_pipelined_two();
    test_pipelined_cap();
    test_malformed_version();
    test_malformed_method();
    test_malformed_empty_path();
    test_partial_headers();
    test_partial_request_line();
    test_empty_input();
    test_null_input();
    test_header_whitespace();
    test_many_headers();
    test_simd_available();
    test_simd_matches_scalar();
    test_simd_byte_classes();
    test_pipelined_empty();
    test_header_limit();
    test_techempower_plaintext();
    test_chunked_simple();
    test_chunked_empty();
    test_chunked_ext_trailer();
    test_chunked_every_prefix();
    test_chunked_then_pipelined();
    test_chunked_body_is_not_a_request();
    test_chunked_malformed();
    test_chunked_malformed_behind_valid();
    test_transfer_encoding_values();
    test_body_copy_content_length();

    printf("\n%d/%d passed", g_passed, g_total);
    if (g_failed) printf(", %d FAILED", g_failed);
    printf("\n");

    return g_failed ? 1 : 0;
}
