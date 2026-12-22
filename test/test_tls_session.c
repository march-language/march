/* test/test_tls_session.c — unit tests for runtime/march_tls_session.c.
 *
 * The server side is a march_tls_session_t on memory BIOs; the client side is
 * a plain OpenSSL SSL on its own memory BIOs. pump() moves ciphertext between
 * them, so no sockets are involved. Each case prints "ok <name>"; any failure
 * prints "FAIL <name>: <why>" and exits 1. */

#include "march_tls_session.h"

#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/x509.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char *g_case = "?";
#define CHECK(cond, why) do { if (!(cond)) { \
    fprintf(stderr, "FAIL %s: %s (line %d)\n", g_case, why, __LINE__); \
    ERR_print_errors_fp(stderr); exit(1); } } while (0)

static EVP_PKEY *g_key;
static X509     *g_cert;

static void make_cert(void) {
    g_key = EVP_EC_gen("P-256");
    CHECK(g_key, "EVP_EC_gen");
    g_cert = X509_new();
    X509_set_version(g_cert, 2);
    ASN1_INTEGER_set(X509_get_serialNumber(g_cert), 1);
    X509_gmtime_adj(X509_getm_notBefore(g_cert), -60);
    X509_gmtime_adj(X509_getm_notAfter(g_cert), 3600);
    X509_set_pubkey(g_cert, g_key);
    X509_NAME *n = X509_NAME_new();
    X509_NAME_add_entry_by_txt(n, "CN", MBSTRING_ASC, (const unsigned char *)"localhost", -1, -1, 0);
    X509_set_subject_name(g_cert, n);
    X509_set_issuer_name(g_cert, n);
    X509_NAME_free(n);
    CHECK(X509_sign(g_cert, g_key, EVP_sha256()) > 0, "X509_sign");
}

static SSL_CTX *server_ctx(void) {
    SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
    CHECK(ctx, "server SSL_CTX_new");
    CHECK(SSL_CTX_use_certificate(ctx, g_cert) == 1, "use_certificate");
    CHECK(SSL_CTX_use_PrivateKey(ctx, g_key) == 1, "use_PrivateKey");
    SSL_CTX_set_alpn_select_cb(ctx, mts_alpn_select_cb, NULL);   /* the runtime's */
    return ctx;
}

typedef struct { SSL *ssl; BIO *rbio, *wbio; } client_t;

/* A client offering [alpn] (wire format; NULL offers no ALPN at all). */
static client_t client_new_alpn(const char *alpn, size_t alpn_len) {
    static SSL_CTX *cctx;
    if (!cctx) {
        cctx = SSL_CTX_new(TLS_client_method());
        SSL_CTX_set_verify(cctx, SSL_VERIFY_NONE, NULL);
    }
    client_t c;
    c.ssl = SSL_new(cctx);
    if (alpn) SSL_set_alpn_protos(c.ssl, (const unsigned char *)alpn, (unsigned)alpn_len);
    c.rbio = BIO_new(BIO_s_mem());
    c.wbio = BIO_new(BIO_s_mem());
    SSL_set_bio(c.ssl, c.rbio, c.wbio);
    SSL_set_connect_state(c.ssl);
    return c;
}

static client_t client_new(void) {
    return client_new_alpn("\x08http/1.1", 9);
}

/* Move all pending ciphertext both ways. feed_chunk 0 = all at once. */
static void pump(march_tls_session_t *s, client_t *c, size_t feed_chunk) {
    char buf[65536];
    for (;;) {
        int moved = 0;
        size_t n;
        while ((n = mts_take_out(s, buf, sizeof buf)) > 0) {
            BIO_write(c->rbio, buf, (int)n); moved = 1;
        }
        int k;
        while ((k = BIO_read(c->wbio, buf, sizeof buf)) > 0) {
            if (feed_chunk == 0) CHECK(mts_feed(s, buf, (size_t)k) == 0, "mts_feed");
            else for (int i = 0; i < k; i += (int)feed_chunk) {
                size_t m = (size_t)(k - i) < feed_chunk ? (size_t)(k - i) : feed_chunk;
                CHECK(mts_feed(s, buf + i, m) == 0, "mts_feed chunk");
            }
            moved = 1;
        }
        if (!moved) break;
    }
}

static void handshake(march_tls_session_t *s, client_t *c, size_t feed_chunk) {
    for (int round = 0; round < 10; round++) {
        SSL_do_handshake(c->ssl);
        pump(s, c, feed_chunk);
        mts_rc rc = mts_handshake(s);
        CHECK(rc != MTS_FAIL, mts_error(s));
        pump(s, c, feed_chunk);
        if (rc == MTS_DONE && SSL_is_init_finished(c->ssl)) return;
    }
    CHECK(0, "handshake did not complete in 10 rounds");
}

static void fill_pattern(unsigned char *p, size_t n) {
    for (size_t i = 0; i < n; i++) p[i] = (unsigned char)(i * 7 + 3);
}

/* Read all plaintext the client can currently see into out; returns count. */
static size_t client_read_all(client_t *c, unsigned char *out, size_t cap) {
    size_t got = 0;
    for (;;) {
        size_t k = 0;
        if (got >= cap) break;
        if (SSL_read_ex(c->ssl, out + got, cap - got, &k) != 1) break;
        got += k;
    }
    return got;
}

static void t_handshake_completes(SSL_CTX *ctx) {
    g_case = "handshake_completes";
    march_tls_session_t *s = mts_new_server(ctx);
    CHECK(s, "mts_new_server");
    client_t c = client_new();
    CHECK(!mts_is_established(s), "established before handshake");
    handshake(s, &c, 0);
    CHECK(mts_is_established(s), "not established");
    const unsigned char *p = NULL; unsigned int plen = 0;
    SSL_get0_alpn_selected(c.ssl, &p, &plen);
    CHECK(plen == 8 && memcmp(p, "http/1.1", 8) == 0, "ALPN not http/1.1");
    SSL_free(c.ssl); mts_free(s);
    printf("ok %s\n", g_case);
}

static void t_roundtrip_100k(SSL_CTX *ctx) {
    g_case = "roundtrip_100k";
    enum { N = 100000 };
    static unsigned char src[N], dst[N + 16];
    fill_pattern(src, N);
    march_tls_session_t *s = mts_new_server(ctx);
    client_t c = client_new();
    handshake(s, &c, 0);
    size_t off = 0;
    while (off < N) {
        size_t w = 0;
        CHECK(SSL_write_ex(c.ssl, src + off, N - off, &w) == 1, "client write");
        off += w;
    }
    pump(s, &c, 0);
    size_t got = 0;
    for (;;) {
        size_t k = 0;
        mts_rc rc = mts_read(s, dst + got, sizeof dst - got, &k);
        got += k;
        if (rc == MTS_NEED_INPUT) break;
        CHECK(rc == MTS_DONE, "mts_read rc");
    }
    CHECK(got == N && memcmp(src, dst, N) == 0, "server read mismatch");
    CHECK(mts_write(s, src, N) == 0, "mts_write");
    CHECK(mts_out_len(s) > 0, "no ciphertext after write");
    pump(s, &c, 0);
    memset(dst, 0, sizeof dst);
    got = client_read_all(&c, dst, N);
    CHECK(got == N && memcmp(src, dst, N) == 0, "client read mismatch");
    SSL_free(c.ssl); mts_free(s);
    printf("ok %s\n", g_case);
}

static void t_one_byte_feeds(SSL_CTX *ctx) {
    g_case = "one_byte_feeds";
    march_tls_session_t *s = mts_new_server(ctx);
    client_t c = client_new();
    handshake(s, &c, 1);
    CHECK(mts_is_established(s), "not established");
    SSL_free(c.ssl); mts_free(s);
    printf("ok %s\n", g_case);
}

static void t_drain_reports_need_input(SSL_CTX *ctx) {
    g_case = "drain_reports_need_input";
    march_tls_session_t *s = mts_new_server(ctx);
    client_t c = client_new();
    handshake(s, &c, 0);
    size_t w;
    CHECK(SSL_write_ex(c.ssl, "hello", 5, &w) == 1, "client write");
    pump(s, &c, 0);
    char buf[64]; size_t k = 0;
    mts_rc rc = mts_read(s, buf, sizeof buf, &k);
    CHECK(rc == MTS_DONE && k == 5 && memcmp(buf, "hello", 5) == 0, "first read");
    rc = mts_read(s, buf, sizeof buf, &k);
    CHECK(rc == MTS_NEED_INPUT && k == 0, "drained read not NEED_INPUT");
    CHECK(mts_has_input(s) == 0, "has_input after drain");
    SSL_free(c.ssl); mts_free(s);
    printf("ok %s\n", g_case);
}

static void t_has_input_with_buffered(SSL_CTX *ctx) {
    g_case = "has_input_with_buffered";
    march_tls_session_t *s = mts_new_server(ctx);
    client_t c = client_new();
    handshake(s, &c, 0);
    size_t w;
    CHECK(SSL_write_ex(c.ssl, "0123456789abcdefghij", 20, &w) == 1, "write 1");
    CHECK(SSL_write_ex(c.ssl, "second-record", 13, &w) == 1, "write 2");
    pump(s, &c, 0);
    char buf[10]; size_t k = 0;
    CHECK(mts_read(s, buf, sizeof buf, &k) == MTS_DONE && k == 10, "read 10");
    CHECK(mts_has_input(s) == 1, "has_input with buffered data");
    SSL_free(c.ssl); mts_free(s);
    printf("ok %s\n", g_case);
}

static void t_close_notify_is_eof(SSL_CTX *ctx) {
    g_case = "close_notify_is_eof";
    march_tls_session_t *s = mts_new_server(ctx);
    client_t c = client_new();
    handshake(s, &c, 0);
    SSL_shutdown(c.ssl);
    pump(s, &c, 0);
    char buf[16]; size_t k = 0;
    CHECK(mts_read(s, buf, sizeof buf, &k) == MTS_EOF, "not EOF after close_notify");
    SSL_free(c.ssl); mts_free(s);
    printf("ok %s\n", g_case);
}

static void t_garbage_fails(SSL_CTX *ctx) {
    g_case = "garbage_fails";
    march_tls_session_t *s = mts_new_server(ctx);
    const char *g = "GET / HTTP/1.1\r\n\r\n";
    CHECK(mts_feed(s, g, strlen(g)) == 0, "feed");
    CHECK(mts_handshake(s) == MTS_FAIL, "garbage did not fail");
    CHECK(mts_error(s) && mts_error(s)[0] != '\0', "empty error");
    mts_free(s);
    printf("ok %s\n", g_case);
}

static void t_shutdown_queues_close_notify(SSL_CTX *ctx) {
    g_case = "shutdown_queues_close_notify";
    march_tls_session_t *s = mts_new_server(ctx);
    client_t c = client_new();
    handshake(s, &c, 0);
    while (mts_out_len(s) > 0) { char b[4096]; mts_take_out(s, b, sizeof b); }
    mts_shutdown(s);
    CHECK(mts_out_len(s) > 0, "no close_notify queued");
    pump(s, &c, 0);
    char buf[16]; size_t k = 0;
    int r = SSL_read_ex(c.ssl, buf, sizeof buf, &k);
    CHECK(r != 1 && SSL_get_error(c.ssl, r) == SSL_ERROR_ZERO_RETURN, "client did not see close_notify");
    SSL_free(c.ssl); mts_free(s);
    printf("ok %s\n", g_case);
}

static void t_buffers_shrink_after_large_transfer(SSL_CTX *ctx) {
    g_case = "buffers_shrink_after_large_transfer";
    enum { N = 4 * 1024 * 1024 };
    unsigned char *big = malloc(N), *dst = malloc(N + 16);
    fill_pattern(big, N);
    march_tls_session_t *s = mts_new_server(ctx);
    client_t c = client_new();
    handshake(s, &c, 0);
    /* Server -> client: 4 MiB encrypted in one go, then all taken out. */
    CHECK(mts_write(s, big, N) == 0, "mts_write 4 MiB");
    pump(s, &c, 0);
    CHECK(client_read_all(&c, dst, N) == N && memcmp(big, dst, N) == 0, "client read 4 MiB");
    /* Client -> server: 4 MiB fed in one go, then all read. */
    size_t off = 0, w = 0;
    while (off < N) { CHECK(SSL_write_ex(c.ssl, big + off, N - off, &w) == 1, "client write"); off += w; }
    pump(s, &c, 0);
    size_t got = 0;
    for (;;) {
        size_t k = 0;
        mts_rc rc = mts_read(s, dst + got, N + 16 - got, &k);
        got += k;
        if (rc == MTS_NEED_INPUT) break;
        CHECK(rc == MTS_DONE, "mts_read rc");
    }
    CHECK(got == N, "server read 4 MiB");
    CHECK(mts_buffer_capacity(s) < 1024 * 1024, "buffers still hold the peak after draining");
    SSL_free(c.ssl); mts_free(s); free(big); free(dst);
    printf("ok %s\n", g_case);
}

/* ── ALPN per listener (mts_set_protocols, mts_alpn_select_cb) ────────── */

#define H1 "\x08http/1.1"
#define H2 "\x02h2"

/* Handshake a session that accepts [protos] with a client offering [alpn];
 * returns 1 when the handshake completed, 0 when it failed.  *server_proto
 * is mts_protocol on success; [client_sel] gets what the client saw chosen. */
static int alpn_case(SSL_CTX *ctx, uint32_t protos, const char *alpn, size_t alpn_len,
                     uint32_t *server_proto, char *client_sel, size_t sel_cap) {
    march_tls_session_t *s = mts_new_server(ctx);
    CHECK(s, "mts_new_server");
    if (protos) mts_set_protocols(s, protos);
    client_t c = client_new_alpn(alpn, alpn_len);
    int ok = 0;
    for (int round = 0; round < 10; round++) {
        SSL_do_handshake(c.ssl);
        pump(s, &c, 0);
        mts_rc rc = mts_handshake(s);
        pump(s, &c, 0);
        if (rc == MTS_FAIL) break;
        if (rc == MTS_DONE && SSL_is_init_finished(c.ssl)) { ok = 1; break; }
    }
    *server_proto = ok ? mts_protocol(s) : 0;
    const unsigned char *p = NULL; unsigned int plen = 0;
    SSL_get0_alpn_selected(c.ssl, &p, &plen);
    snprintf(client_sel, sel_cap, "%.*s", (int)plen, p ? (const char *)p : "");
    SSL_free(c.ssl); mts_free(s);
    return ok;
}

static void t_alpn_per_listener(SSL_CTX *ctx) {
    g_case = "alpn_per_listener";
    uint32_t got; char sel[32];
    /* No protocols set: HTTP/1.1, as before listeners carried a list. */
    CHECK(alpn_case(ctx, 0, H2 H1, 12, &got, sel, sizeof sel), "default handshake");
    CHECK(strcmp(sel, "http/1.1") == 0 && got == MTS_PROTO_HTTP1, "default picks http/1.1");
    /* [Http1]: never h2, even when the client prefers it. */
    uint32_t h1 = MTS_PROTOS(MTS_PROTO_HTTP1, 0);
    CHECK(alpn_case(ctx, h1, H2 H1, 12, &got, sel, sizeof sel), "h1 handshake");
    CHECK(strcmp(sel, "http/1.1") == 0 && got == MTS_PROTO_HTTP1, "h1 listener picks http/1.1");
    /* [Http1] and a client offering only h2: no ALPN, served HTTP/1.1. */
    CHECK(alpn_case(ctx, h1, H2, 3, &got, sel, sizeof sel), "h1 listener, h2-only client");
    CHECK(sel[0] == 0 && got == 0, "no ALPN agreed");
    /* [Http2, Http1]: the server's order wins over the client's. */
    uint32_t h21 = MTS_PROTOS(MTS_PROTO_H2, MTS_PROTO_HTTP1);
    CHECK(alpn_case(ctx, h21, H1 H2, 12, &got, sel, sizeof sel), "h2,h1 handshake");
    CHECK(strcmp(sel, "h2") == 0 && got == MTS_PROTO_H2, "server preference: h2");
    CHECK(alpn_case(ctx, h21, H1, 9, &got, sel, sizeof sel), "h2,h1 listener, h1 client");
    CHECK(strcmp(sel, "http/1.1") == 0 && got == MTS_PROTO_HTTP1, "falls back to http/1.1");
    /* [Http1, Http2]: http/1.1 first. */
    uint32_t h12 = MTS_PROTOS(MTS_PROTO_HTTP1, MTS_PROTO_H2);
    CHECK(alpn_case(ctx, h12, H2 H1, 12, &got, sel, sizeof sel), "h1,h2 handshake");
    CHECK(strcmp(sel, "http/1.1") == 0, "server preference: http/1.1");
    /* [Http2] only: a client without h2 is refused (no_application_protocol). */
    uint32_t h2 = MTS_PROTOS(MTS_PROTO_H2, 0);
    CHECK(alpn_case(ctx, h2, H2 H1, 12, &got, sel, sizeof sel), "h2-only handshake");
    CHECK(strcmp(sel, "h2") == 0 && got == MTS_PROTO_H2, "h2-only picks h2");
    CHECK(!alpn_case(ctx, h2, H1, 9, &got, sel, sizeof sel), "h2-only listener refuses an h1 client");
    /* A client with no ALPN at all is not refused by the callback (it never
     * runs); mts_protocol says nothing was agreed, for the caller to decide. */
    CHECK(alpn_case(ctx, h2, NULL, 0, &got, sel, sizeof sel), "no-ALPN client handshake");
    CHECK(got == 0, "no protocol agreed without ALPN");
    /* A malformed client list (a length past the end) is no match. */
    CHECK(!alpn_case(ctx, h2, "\x05h2", 3, &got, sel, sizeof sel) || got == 0,
          "malformed client list never selects");
    printf("ok %s\n", g_case);
}

/* TLS 1.2 with [cipher] against a listener speaking [protos]; the protocol
 * agreed, or 99 when the handshake is refused. */
static uint32_t tls12_protocol(SSL_CTX *ctx, const char *cipher, uint32_t protos) {
    march_tls_session_t *s = mts_new_server(ctx);
    CHECK(s, "mts_new_server");
    mts_set_protocols(s, protos);
    client_t c = client_new_alpn("\x02h2\x08http/1.1", 12);
    CHECK(SSL_set_max_proto_version(c.ssl, TLS1_2_VERSION) == 1, "client max TLS 1.2");
    CHECK(SSL_set_cipher_list(c.ssl, cipher) == 1, cipher);
    uint32_t got = 98;
    for (int round = 0; round < 10 && got == 98; round++) {
        SSL_do_handshake(c.ssl);
        pump(s, &c, 0);
        mts_rc rc = mts_handshake(s);
        pump(s, &c, 0);
        if (rc == MTS_FAIL) got = 99;
        else if (rc == MTS_DONE) got = mts_protocol(s);
    }
    SSL_free(c.ssl);
    mts_free(s);
    ERR_clear_error();
    return got;
}

/* RFC 9113 §9.2.2: h2 is never agreed on a cipher Appendix A prohibits. */
static void t_h2_needs_good_tls(SSL_CTX *ctx) {
    g_case = "h2_needs_good_tls";
    uint32_t both = MTS_PROTOS(MTS_PROTO_H2, MTS_PROTO_HTTP1), h2 = MTS_PROTOS(MTS_PROTO_H2, 0);
    static const char *const bad[] = { "ECDHE+AES+SHA", "kRSA+AESGCM", "ECDHE-ECDSA-AES128-SHA256:ECDHE-RSA-AES128-SHA256:ECDHE-ECDSA-AES256-SHA:ECDHE-RSA-AES256-SHA" };
    static const char *const good[] = { "ECDHE+AESGCM", "ECDHE+CHACHA20" };
    for (int i = 0; i < 2; i++) {
        CHECK(tls12_protocol(ctx, good[i], both) == MTS_PROTO_H2, good[i]);
        CHECK(tls12_protocol(ctx, good[i], h2) == MTS_PROTO_H2, good[i]);
    }
    for (int i = 0; i < 3; i++) {
        /* An EC certificate has no RSA key exchange: that one cannot connect. */
        uint32_t p = tls12_protocol(ctx, bad[i], both);
        CHECK(p == MTS_PROTO_HTTP1 || (i == 1 && p == 99), bad[i]);
        CHECK(tls12_protocol(ctx, bad[i], h2) == 99, bad[i]);
    }
}

int main(void) {
    make_cert();
    SSL_CTX *ctx = server_ctx();
    t_handshake_completes(ctx);
    t_roundtrip_100k(ctx);
    t_one_byte_feeds(ctx);
    t_drain_reports_need_input(ctx);
    t_has_input_with_buffered(ctx);
    t_close_notify_is_eof(ctx);
    t_garbage_fails(ctx);
    t_shutdown_queues_close_notify(ctx);
    t_buffers_shrink_after_large_transfer(ctx);
    t_alpn_per_listener(ctx);
    t_h2_needs_good_tls(ctx);
    SSL_CTX_free(ctx);
    printf("all tls session tests passed\n");
    return 0;
}
