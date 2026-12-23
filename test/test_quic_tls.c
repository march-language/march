/* The vendored ngtcp2 over OpenSSL, on a simulated lossy link.
 *
 *   scripts/quic-tls-test.sh [--sanitize] [--runtime-flags] [-- ARGS]
 *   ARGS: --seeds N            seeds per case (default 200)
 *         --only NAME          one case
 *         --only NAME --seed N one run, to replay a failure
 */
#include "quic_sim.h"

#include <openssl/crypto.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* The two ends of the run in progress; the runner frees them. */
static qs_ep client, server;
static SSL_CTX *cctx, *sctx;

#define CHECK(x)                                                               \
  do {                                                                         \
    if (!(x)) {                                                                \
      printf("  %s:%d: %s\n", __FILE__, __LINE__, #x);                         \
      return 1;                                                                \
    }                                                                          \
  } while (0)

static qs_result run(const qs_opts *o) {
  return qs_run(&client, &server, cctx, sctx, o);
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

static const struct {
  const char *name;
  int (*fn)(uint64_t seed);
  int seeded; /* once per seed, else once */
} cases[] = {
    {"handshake", case_handshake, 1},
    {"transfer", case_transfer, 1},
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
      qs_ep_free(&client);
      qs_ep_free(&server);
    }
    if (!bad) printf("ok %s\n", cases[c].name);
    failed += bad;
  }
  SSL_CTX_free(cctx);
  SSL_CTX_free(sctx);
  ngtcp2_crypto_ossl_free();
  if (!ran) { fprintf(stderr, "test_quic_tls: no case named %s\n", only); return 2; }
  return failed ? 1 : 0;
}
