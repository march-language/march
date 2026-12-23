/* The vendored ngtcp2 over OpenSSL, on a simulated lossy link.
 *
 *   scripts/quic-tls-test.sh [--sanitize] [--runtime-flags] [-- ARGS]
 *   ARGS: --seeds N            seeds per case (default 200)
 *         --only NAME          one case
 *         --only NAME --seed N one run, to replay a failure
 */
#include "quic_sim.h"

#include <openssl/err.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* The two ends of the run in progress; the runner frees them. */
static qs_ep client, server;
static SSL_CTX *cctx, *sctx;
static SSL_CTX *sctx_big; /* a certificate of many packets */
static SSL_CTX *sctx_p256; /* forces a HelloRetryRequest */
static SSL_SESSION *ticket; /* the last one a client was given */

#define CHECK(x)                                                               \
  do {                                                                         \
    if (!(x)) {                                                                \
      printf("  %s:%d: %s\n", __FILE__, __LINE__, #x);                         \
      return 1;                                                                \
    }                                                                          \
  } while (0)

static qs_result run_on(SSL_CTX *srv, const qs_opts *o) {
  return qs_run(&client, &server, cctx, srv, o);
}

static qs_result run(const qs_opts *o) { return run_on(sctx, o); }

static void free_ends(void) {
  qs_ep_free(&client);
  qs_ep_free(&server);
}

static int keep_ticket(SSL *ssl, SSL_SESSION *s) {
  (void)ssl;
  SSL_SESSION_free(ticket);
  ticket = s;
  return 1; /* we own it */
}

static int alpn_is(SSL *ssl, const char *want) {
  const unsigned char *p;
  unsigned n;
  SSL_get0_alpn_selected(ssl, &p, &n);
  return n == strlen(want) && memcmp(p, want, n) == 0;
}

static int case_handshake(uint64_t seed) {
  qs_opts o = {.seed = seed, .max_events = -1};
  qs_result r = run(&o);
  CHECK(r.done && client.hs_done && server.hs_done);
  CHECK(alpn_is(client.ssl, "march") && alpn_is(server.ssl, "march"));
  CHECK(strcmp(SSL_get0_group_name(client.ssl), "X25519MLKEM768") == 0);
  return 0;
}

static int case_transfer(uint64_t seed) {
  qs_opts o = {.seed = seed, .send_bytes = 1 << 20, .max_events = -1};
  qs_result r = run(&o);
  CHECK(r.done && server.fin && server.rx_bytes == (1 << 20));
  return 0;
}

/* ── Loss, long flights, retries ──────────────────────────────────────── */

/* Under loss, both ends keep trying for an hour of simulated time.  The
 * post-quantum ClientHello fills two packets, and ngtcp2 will not start a
 * connection from the second alone, so at 30% loss an unlucky seed needs more
 * doublings of the probe timer than the usual 60 s idle timeout allows. */
#define PATIENT .idle_ms = 3600 * 1000

static int case_loss_transfer(uint64_t seed) {
  qs_opts o = {.seed = seed, .loss_pct = 10, PATIENT, .send_bytes = 1 << 18, .max_events = -1};
  qs_result r = run(&o);
  CHECK(r.done && server.rx_bytes == 262144);
  return 0;
}

static int case_loss_handshake(uint64_t seed) {
  qs_opts o = {.seed = seed, .loss_pct = 30, PATIENT, .max_events = -1};
  qs_result r = run(&o);
  CHECK(r.done && client.hs_done && server.hs_done);
  return 0;
}

static int case_big_certificate(uint64_t seed) {
  qs_opts o = {.seed = seed, .loss_pct = 10, PATIENT, .send_bytes = 1000, .max_events = -1};
  qs_result r = run_on(sctx_big, &o);
  CHECK(r.done);
  return 0;
}

static int case_hello_retry(uint64_t seed) {
  qs_opts o = {.seed = seed, .loss_pct = 10, PATIENT, .send_bytes = 1000, .max_events = -1};
  qs_result r = run_on(sctx_p256, &o);
  CHECK(r.done);
  CHECK(strcmp(SSL_get0_group_name(client.ssl), "secp256r1") == 0);
  return 0;
}

static int case_key_update(uint64_t seed) {
  qs_opts o = {.seed = seed, .loss_pct = 5, PATIENT, .send_bytes = 1 << 18,
               .update_key = 1, .max_events = -1};
  qs_result r = run(&o);
  CHECK(r.done && r.updated_at < 262144);
  return 0;
}

static int case_duplicates(uint64_t seed) {
  qs_opts o = {.seed = seed, .loss_pct = 5, PATIENT, .dup_pct = 20, .send_bytes = 1 << 17,
               .max_events = -1};
  qs_result r = run(&o);
  CHECK(r.done && server.rx_bytes == 131072);
  return 0;
}

/* ── Connections that end early ───────────────────────────────────────── */

/* Freed part-way through a handshake: what is checked is that no sanitizer,
 * assertion or leak report appears. */
static int case_abandoned(uint64_t seed) {
  for (uint64_t i = 0; i < 5; i++) {
    qs_opts o = {.seed = seed * 5 + i, .loss_pct = 10, PATIENT, .send_bytes = 1 << 16,
                 .max_events = (long)((seed * 5 + i) % 60)};
    run_on(i % 2 ? sctx_big : sctx_p256, &o);
    free_ends();
  }
  return 0;
}

static int case_resumption(uint64_t seed) {
  qs_opts o = {.seed = seed, .send_bytes = 1 << 16, .max_events = -1};
  SSL_SESSION_free(ticket);
  ticket = NULL;
  qs_result r1 = run(&o);
  CHECK(r1.done && ticket != NULL);
  CHECK(!SSL_session_reused(client.ssl));
  free_ends();

  SSL_SESSION *t = ticket;
  ticket = NULL;
  o.resume = t;
  qs_result r2 = run(&o);
  SSL_SESSION_free(t);
  CHECK(r2.done && SSL_session_reused(client.ssl) && SSL_session_reused(server.ssl));
  return 0;
}

static int case_alpn_mismatch(uint64_t seed) {
  qs_opts o = {.seed = seed, .alpn = "other", .max_events = -1};
  qs_result r = run(&o);
  CHECK(!r.done && server.err == NGTCP2_ERR_CRYPTO);
  CHECK(client.peer_code == (NGTCP2_CRYPTO_ERROR | 120)); /* no_application_protocol */
  return 0;
}

static int case_untrusted_cert(uint64_t seed) {
  qs_opts o = {.seed = seed, .max_events = -1};
  SSL_CTX *strict = qs_client_ctx(1);
  qs_run(&client, &server, strict, sctx, &o);
  SSL_CTX_free(strict); /* the SSL holds its own reference */
  CHECK(!client.hs_done && !server.hs_done && client.err == NGTCP2_ERR_CRYPTO);
  CHECK(server.peer_code == (NGTCP2_CRYPTO_ERROR | 48)); /* unknown_ca */
  return 0;
}

static int case_peer_vanishes(uint64_t seed) {
  qs_opts o = {.seed = seed, .drop_from_server = 1, .max_events = -1};
  qs_result r = run(&o);
  CHECK(!r.done && client.err == NGTCP2_ERR_IDLE_CLOSE);
  CHECK(client.err_ms == 60000 && r.datagrams < 100);
  return 0;
}

/* ── Hostile first datagrams ──────────────────────────────────────────── */

/* ngtcp2 1.25 aborted on this one: an assertion any client could reach. */
static int case_empty_datagram(uint64_t seed) {
  uint8_t buf[1] = {0};
  (void)seed;
  CHECK(qs_server_datagram(&server, sctx, buf, 0) == QS_IGNORED && server.conn == NULL);
  return 0;
}

/* Even k: random bytes.  Odd k: random bytes behind a well-formed QUIC v1
 * Initial header, which gets as far as a new connection and fails to decrypt
 * there.  (An attacker can encrypt an Initial properly; that is for the engine's
 * fuzzer, slice 2.) */
static int case_garbage(uint64_t seed) {
  uint8_t buf[1500];
  uint64_t x = (seed + 1) * 0x9E3779B97F4A7C15u;
  int reached = 0;
  for (int k = 0; k < 40000; k++) {
    for (size_t i = 0; i < sizeof buf; i += 8) { /* xorshift64 */
      x ^= x << 13; x ^= x >> 7; x ^= x << 17;
      memcpy(buf + i, &x, sizeof buf - i < 8 ? sizeof buf - i : 8);
    }
    size_t n = 1 + (size_t)((x >> 20) % sizeof buf);
    if (k % 2) {
      size_t dcidlen = 8 + (x >> 40) % 13, scidlen = (x >> 48) % 21, at = 0;
      n = 1200 + (size_t)((x >> 20) % 301);
      buf[at++] = 0xc0 | (buf[0] & 0x0f);
      buf[at++] = 0; buf[at++] = 0; buf[at++] = 0; buf[at++] = 1;
      buf[at++] = (uint8_t)dcidlen; at += dcidlen;
      buf[at++] = (uint8_t)scidlen; at += scidlen;
      buf[at++] = 0; /* no token */
      size_t rest = n - at - 2; /* length, a two-byte varint */
      buf[at++] = (uint8_t)(0x40 | rest >> 8); buf[at++] = (uint8_t)rest;
    }
    if (qs_server_datagram(&server, sctx, buf, n) == QS_DROPPED) reached++;
    CHECK(!server.hs_done);
    qs_ep_free(&server);
  }
  CHECK(reached >= 20000); /* every well-formed header */
  return 0;
}

static const struct {
  const char *name;
  int (*fn)(uint64_t seed);
  int seeded; /* once per seed, else once */
} cases[] = {
    {"handshake", case_handshake, 1},
    {"transfer", case_transfer, 1},
    {"loss_transfer", case_loss_transfer, 1},
    {"loss_handshake", case_loss_handshake, 1},
    {"big_certificate", case_big_certificate, 1},
    {"hello_retry", case_hello_retry, 1},
    {"key_update", case_key_update, 1},
    {"duplicates", case_duplicates, 1},
    {"abandoned", case_abandoned, 1},
    {"resumption", case_resumption, 0},
    {"alpn_mismatch", case_alpn_mismatch, 0},
    {"untrusted_cert", case_untrusted_cert, 0},
    {"peer_vanishes", case_peer_vanishes, 0},
    {"empty_datagram", case_empty_datagram, 0},
    {"garbage", case_garbage, 0},
};

int main(int argc, char **argv) {
  long seeds = 200, one_seed = -1;
  const char *only = NULL;
  int failed = 0, ran = 0;
  for (int i = 1; i < argc; i++) {
    if (i + 1 < argc && strcmp(argv[i], "--seeds") == 0) seeds = atol(argv[++i]);
    else if (i + 1 < argc && strcmp(argv[i], "--seed") == 0) one_seed = atol(argv[++i]);
    else if (i + 1 < argc && strcmp(argv[i], "--only") == 0) only = argv[++i];
    else { fprintf(stderr, "test_quic_tls: unknown argument %s\n", argv[i]); return 2; }
  }
  if (seeds < 1) { fprintf(stderr, "test_quic_tls: --seeds must be at least 1\n"); return 2; }
  setvbuf(stdout, NULL, _IOLBF, 0);
  if (ngtcp2_crypto_ossl_init() != 0) { fprintf(stderr, "ngtcp2_crypto_ossl_init failed\n"); return 1; }
  cctx = qs_client_ctx(0);
  sctx = qs_server_ctx(0, NULL);
  sctx_big = qs_server_ctx(300, NULL);
  sctx_p256 = qs_server_ctx(0, "P-256");
  SSL_CTX_set_session_cache_mode(cctx, SSL_SESS_CACHE_CLIENT | SSL_SESS_CACHE_NO_INTERNAL);
  SSL_CTX_sess_set_new_cb(cctx, keep_ticket);

  for (size_t c = 0; c < sizeof cases / sizeof *cases; c++) {
    if (only && strcmp(only, cases[c].name) != 0) continue;
    ran++;
    long first = one_seed >= 0 ? one_seed : 1;
    long last = one_seed >= 0 ? one_seed : cases[c].seeded ? seeds : 1;
    int bad = 0;
    for (long s = first; s <= last && !bad; s++) {
      bad = cases[c].fn((uint64_t)s);
      if (bad)
        printf("FAIL %s seed=%ld err=client:%s,server:%s\n", cases[c].name, s,
               client.err ? ngtcp2_strerror(client.err) : "none",
               server.err ? ngtcp2_strerror(server.err) : "none");
      free_ends();
      ERR_clear_error(); /* the failures some cases provoke */
    }
    if (!bad) printf("ok %s\n", cases[c].name);
    failed += bad;
  }
  SSL_SESSION_free(ticket);
  SSL_CTX_free(cctx);
  SSL_CTX_free(sctx);
  SSL_CTX_free(sctx_big);
  SSL_CTX_free(sctx_p256);
  ngtcp2_crypto_ossl_free();
  if (!ran) { fprintf(stderr, "test_quic_tls: no case named %s\n", only); return 2; }
  return failed ? 1 : 0;
}
