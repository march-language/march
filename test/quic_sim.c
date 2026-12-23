/* See quic_sim.h. */
#include "quic_sim.h"

#include <netinet/in.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/rand.h>
#include <openssl/x509v3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MS NGTCP2_MILLISECONDS
#define DATAGRAM_MAX 1500
#define QUEUE_MAX 4096
#define CID_LEN 16
/* Longer than any case needs; the idle timeout (60 s) ends a dead run first. */
#define RUN_LIMIT (600 * NGTCP2_SECONDS)

static void die(const char *what) {
  fprintf(stderr, "quic_sim: %s failed\n", what);
  ERR_print_errors_fp(stderr);
  abort();
}

/* ── The link ─────────────────────────────────────────────────────────── */

typedef struct {
  uint8_t data[DATAGRAM_MAX];
  size_t len;
  uint64_t arrives;
  int to_server;
} datagram;

static struct {
  uint64_t now;
  uint64_t rng;
  const qs_opts *opts;
  qs_result *result;
  datagram queue[QUEUE_MAX];
  int queued;
} sim = {.now = 1000 * MS, .rng = 1};

static uint32_t rnd32(void) { /* xorshift64 */
  sim.rng ^= sim.rng << 13;
  sim.rng ^= sim.rng >> 7;
  sim.rng ^= sim.rng << 17;
  return (uint32_t)(sim.rng >> 16);
}

static int chance(int pct) { return (int)(rnd32() % 100) < pct; }

static void enqueue(const uint8_t *p, size_t n, int to_server, uint64_t delay) {
  if (sim.queued == QUEUE_MAX) die("the simulated link's queue is full: enqueue");
  datagram *d = &sim.queue[sim.queued++];
  memcpy(d->data, p, n);
  d->len = n;
  d->to_server = to_server;
  d->arrives = sim.now + delay;
}

static void link_send(const qs_ep *from, const uint8_t *p, size_t n) {
  const qs_opts *o = sim.opts;
  sim.result->datagrams++;
  if (from->is_server && o->drop_from_server) return;
  if (chance(o->loss_pct)) return;
  uint64_t delay = 10 * MS + (o->loss_pct > 0 ? rnd32() % 8 * MS : 0);
  enqueue(p, n, !from->is_server, delay);
  if (chance(o->dup_pct)) enqueue(p, n, !from->is_server, delay + 3 * MS);
}

/* ── The stream's bytes ───────────────────────────────────────────────── */

/* One buffer that never changes: ngtcp2 reads stream data again when it
 * retransmits, so the bytes must stay put until they are acknowledged. */
static uint8_t payload[QS_MAX_SEND];

static uint8_t payload_byte(uint64_t i) { return (uint8_t)(i * 31); }

static void payload_init(void) {
  if (payload[1] != 0) return;
  for (size_t i = 0; i < sizeof payload; i++) payload[i] = payload_byte(i);
}

/* ── ngtcp2 callbacks ─────────────────────────────────────────────────── */

static ngtcp2_conn *ref_get_conn(ngtcp2_crypto_conn_ref *ref) {
  return ((qs_ep *)ref->user_data)->conn;
}

static void on_rand(uint8_t *dest, size_t n, const ngtcp2_rand_ctx *ctx) {
  (void)ctx;
  while (n--) *dest++ = (uint8_t)rnd32();
}

static int on_new_cid(ngtcp2_conn *conn, ngtcp2_cid *cid, uint8_t *token,
                      size_t cidlen, void *user) {
  (void)conn; (void)user;
  if (RAND_bytes(cid->data, (int)cidlen) != 1 ||
      RAND_bytes(token, NGTCP2_STATELESS_RESET_TOKENLEN) != 1)
    return NGTCP2_ERR_CALLBACK_FAILURE;
  cid->datalen = cidlen;
  return 0;
}

static int on_handshake_done(ngtcp2_conn *conn, void *user) {
  (void)conn;
  ((qs_ep *)user)->hs_done = 1;
  return 0;
}

static int on_stream_data(ngtcp2_conn *conn, uint32_t flags, int64_t stream,
                          uint64_t offset, const uint8_t *data, size_t n,
                          void *user, void *stream_user) {
  qs_ep *e = user;
  (void)stream_user;
  for (size_t i = 0; i < n; i++)
    if (data[i] != payload_byte(offset + i)) return NGTCP2_ERR_CALLBACK_FAILURE;
  e->rx_bytes += n;
  if (flags & NGTCP2_STREAM_DATA_FLAG_FIN) e->fin = 1;
  if (ngtcp2_conn_extend_max_stream_offset(conn, stream, n) != 0)
    return NGTCP2_ERR_CALLBACK_FAILURE;
  ngtcp2_conn_extend_max_offset(conn, n);
  return 0;
}

static int on_update_key(ngtcp2_conn *conn, uint8_t *rx_secret, uint8_t *tx_secret,
                         ngtcp2_crypto_aead_ctx *rx_aead, uint8_t *rx_iv,
                         ngtcp2_crypto_aead_ctx *tx_aead, uint8_t *tx_iv,
                         const uint8_t *cur_rx, const uint8_t *cur_tx,
                         size_t secretlen, void *user) {
  ((qs_ep *)user)->key_updates++;
  return ngtcp2_crypto_update_key_cb(conn, rx_secret, tx_secret, rx_aead, rx_iv,
                                     tx_aead, tx_iv, cur_rx, cur_tx, secretlen, user);
}

static ngtcp2_callbacks callbacks(int is_server) {
  ngtcp2_callbacks c;
  memset(&c, 0, sizeof c);
  if (is_server) {
    c.recv_client_initial = ngtcp2_crypto_recv_client_initial_cb;
  } else {
    c.client_initial = ngtcp2_crypto_client_initial_cb;
    c.recv_retry = ngtcp2_crypto_recv_retry_cb;
  }
  c.recv_crypto_data = ngtcp2_crypto_recv_crypto_data_cb;
  c.encrypt = ngtcp2_crypto_encrypt_cb;
  c.decrypt = ngtcp2_crypto_decrypt_cb;
  c.hp_mask = ngtcp2_crypto_hp_mask_cb;
  c.delete_crypto_aead_ctx = ngtcp2_crypto_delete_crypto_aead_ctx_cb;
  c.delete_crypto_cipher_ctx = ngtcp2_crypto_delete_crypto_cipher_ctx_cb;
  c.get_path_challenge_data = ngtcp2_crypto_get_path_challenge_data_cb;
  c.version_negotiation = ngtcp2_crypto_version_negotiation_cb;
  c.update_key = on_update_key;
  c.rand = on_rand;
  c.get_new_connection_id = on_new_cid;
  c.handshake_completed = on_handshake_done;
  c.recv_stream_data = on_stream_data;
  return c;
}

/* ── Endpoints ────────────────────────────────────────────────────────── */

static struct sockaddr_in client_addr, server_addr;

static ngtcp2_path path_of(int is_server) {
  client_addr.sin_family = server_addr.sin_family = AF_INET;
  client_addr.sin_addr.s_addr = server_addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  client_addr.sin_port = htons(1);
  server_addr.sin_port = htons(2);
  ngtcp2_addr c = {(ngtcp2_sockaddr *)&client_addr, sizeof client_addr};
  ngtcp2_addr s = {(ngtcp2_sockaddr *)&server_addr, sizeof server_addr};
  return is_server ? (ngtcp2_path){.local = s, .remote = c}
                   : (ngtcp2_path){.local = c, .remote = s};
}

static ngtcp2_cid random_cid(void) {
  ngtcp2_cid cid = {.datalen = CID_LEN};
  if (RAND_bytes(cid.data, CID_LEN) != 1) die("RAND_bytes");
  return cid;
}

static void conn_params(ngtcp2_settings *st, ngtcp2_transport_params *p) {
  ngtcp2_settings_default(st);
  st->initial_ts = sim.now;
  ngtcp2_transport_params_default(p);
  p->initial_max_data = 1 << 20;
  p->initial_max_stream_data_bidi_local = 1 << 18;
  p->initial_max_stream_data_bidi_remote = 1 << 18;
  p->initial_max_streams_bidi = 8;
  p->max_idle_timeout = 60 * NGTCP2_SECONDS;
}

static void ep_tls(qs_ep *e, SSL_CTX *ctx) {
  if (!(e->ssl = SSL_new(ctx))) die("SSL_new");
  if (ngtcp2_crypto_ossl_ctx_new(&e->octx, e->ssl) != 0) die("ngtcp2_crypto_ossl_ctx_new");
  e->ref.get_conn = ref_get_conn;
  e->ref.user_data = e;
  SSL_set_app_data(e->ssl, &e->ref);
  if (e->is_server) {
    if (ngtcp2_crypto_ossl_configure_server_session(e->ssl) != 0) die("configure_server_session");
    SSL_set_accept_state(e->ssl);
  } else {
    if (ngtcp2_crypto_ossl_configure_client_session(e->ssl) != 0) die("configure_client_session");
    SSL_set_connect_state(e->ssl);
  }
  ngtcp2_conn_set_tls_native_handle(e->conn, e->octx);
}

static void client_init(qs_ep *e, SSL_CTX *ctx, const qs_opts *o) {
  ngtcp2_callbacks cb = callbacks(0);
  ngtcp2_settings st;
  ngtcp2_transport_params params;
  ngtcp2_path path = path_of(0);
  ngtcp2_cid dcid = random_cid(), scid = random_cid();
  conn_params(&st, &params);
  if (ngtcp2_conn_client_new(&e->conn, &dcid, &scid, &path, NGTCP2_PROTO_VER_V1,
                             &cb, &st, &params, NULL, e) != 0)
    die("ngtcp2_conn_client_new");
  ep_tls(e, ctx);

  const char *alpn = o->alpn ? o->alpn : "march";
  unsigned char wire[64];
  size_t n = strlen(alpn);
  if (n > sizeof wire - 1) die("ALPN name length");
  wire[0] = (unsigned char)n;
  memcpy(wire + 1, alpn, n);
  if (SSL_set_alpn_protos(e->ssl, wire, (unsigned)n + 1) != 0) die("SSL_set_alpn_protos");
  if (SSL_set_tlsext_host_name(e->ssl, "localhost") != 1) die("SSL_set_tlsext_host_name");
  if (o->resume && SSL_set_session(e->ssl, o->resume) != 1) die("SSL_set_session");
}

static void server_init(qs_ep *e, SSL_CTX *ctx, const ngtcp2_pkt_hd *hd) {
  ngtcp2_callbacks cb = callbacks(1);
  ngtcp2_settings st;
  ngtcp2_transport_params params;
  ngtcp2_path path = path_of(1);
  ngtcp2_cid scid = random_cid();
  conn_params(&st, &params);
  params.original_dcid = hd->dcid;
  params.original_dcid_present = 1;
  e->is_server = 1;
  if (ngtcp2_conn_server_new(&e->conn, &hd->scid, &scid, &path, hd->version, &cb,
                             &st, &params, NULL, e) != 0)
    die("ngtcp2_conn_server_new");
  ep_tls(e, ctx);
}

/* The order matters: ngtcp2's OpenSSL backend may be called back from SSL_free
 * unless the app data is cleared, and an SSL freed without a TLS shutdown
 * (QUIC has none) makes OpenSSL mark its session as not resumable. */
void qs_ep_free(qs_ep *e) {
  if (e->conn) {
    SSL_set_app_data(e->ssl, NULL);
    SSL_set_shutdown(e->ssl, SSL_SENT_SHUTDOWN | SSL_RECEIVED_SHUTDOWN);
    ngtcp2_conn_del(e->conn);
    ngtcp2_crypto_ossl_ctx_del(e->octx);
    SSL_free(e->ssl);
  }
  memset(e, 0, sizeof *e);
}

/* Record the first error and tell the peer. */
static void ep_fail(qs_ep *e, int err) {
  if (e->err) return;
  e->err = err;
  if (err == NGTCP2_ERR_IDLE_CLOSE) return; /* closes silently (RFC 9000, 10.1) */
  ngtcp2_ccerr ce;
  ngtcp2_ccerr_default(&ce);
  if (err == NGTCP2_ERR_CRYPTO)
    ngtcp2_ccerr_set_tls_alert(&ce, ngtcp2_conn_get_tls_alert(e->conn), NULL, 0);
  else
    ngtcp2_ccerr_set_liberr(&ce, err, NULL, 0);
  uint8_t buf[DATAGRAM_MAX];
  ngtcp2_pkt_info pi;
  ngtcp2_ssize n = ngtcp2_conn_write_connection_close(e->conn, NULL, &pi, buf,
                                                      sizeof buf, &ce, sim.now);
  if (n > 0) link_send(e, buf, (size_t)n);
}

static int ep_live(const qs_ep *e) { return e->conn && !e->err; }

/* 0: used; -1: the server connection was forgotten, as ngtcp2 asked. */
static int ep_read(qs_ep *e, const uint8_t *p, size_t n) {
  ngtcp2_path path = path_of(e->is_server);
  ngtcp2_pkt_info pi = {0};
  int rv = ngtcp2_conn_read_pkt(e->conn, &path, &pi, p, n, sim.now);
  if (rv == 0) return 0;
  if (rv == NGTCP2_ERR_DRAINING) { /* the peer closed */
    e->err = rv;
    e->peer_code = ngtcp2_conn_get_ccerr(e->conn)->error_code;
    return 0;
  }
  if (e->is_server && (rv == NGTCP2_ERR_RETRY || rv == NGTCP2_ERR_DROP_CONN)) {
    if (sim.result) sim.result->server_retries++;
    qs_ep_free(e);
    return -1;
  }
  ep_fail(e, rv);
  return 0;
}

int qs_server_datagram(qs_ep *e, SSL_CTX *ctx, const uint8_t *p, size_t n) {
  if (n == 0) return -1; /* ngtcp2 asserts on an empty datagram */
  if (!e->conn) {
    /* The order a server uses: find the connection id, then ask whether this
     * can start a connection. */
    ngtcp2_version_cid vc;
    ngtcp2_pkt_hd hd;
    if (ngtcp2_pkt_decode_version_cid(&vc, p, n, CID_LEN) != 0) return -1;
    if (ngtcp2_accept(&hd, p, n) != 0) return -1;
    server_init(e, ctx, &hd);
  }
  return e->err ? -1 : ep_read(e, p, n);
}

/* ── One run ──────────────────────────────────────────────────────────── */

/* Send everything e may send now: stream bytes from *off, then other frames. */
static void ep_write(qs_ep *e, int64_t stream, size_t *off, size_t total) {
  uint8_t buf[DATAGRAM_MAX];
  while (ep_live(e) && !ngtcp2_conn_in_draining_period(e->conn)) {
    ngtcp2_path_storage ps;
    ngtcp2_pkt_info pi;
    ngtcp2_ssize taken = -1, n;
    ngtcp2_path_storage_zero(&ps);
    size_t left = stream >= 0 ? total - *off : 0;
    if (left > 0) {
      ngtcp2_vec v = {payload + *off, left < 4096 ? left : 4096};
      uint32_t flags = v.len == left ? NGTCP2_WRITE_STREAM_FLAG_FIN : 0;
      n = ngtcp2_conn_writev_stream(e->conn, &ps.path, &pi, buf, sizeof buf, &taken,
                                    flags, stream, &v, 1, sim.now);
      if (n == NGTCP2_ERR_STREAM_DATA_BLOCKED)
        n = ngtcp2_conn_write_pkt(e->conn, &ps.path, &pi, buf, sizeof buf, sim.now);
      else if (taken > 0)
        *off += (size_t)taken;
    } else {
      n = ngtcp2_conn_write_pkt(e->conn, &ps.path, &pi, buf, sizeof buf, sim.now);
    }
    if (n < 0) { ep_fail(e, (int)n); return; }
    if (n == 0) return;
    ngtcp2_conn_update_pkt_tx_time(e->conn, sim.now);
    link_send(e, buf, (size_t)n);
  }
}

static int next_datagram(void) { /* index, or -1 */
  int best = -1;
  for (int i = 0; i < sim.queued; i++)
    if (best < 0 || sim.queue[i].arrives < sim.queue[best].arrives) best = i;
  return best;
}

qs_result qs_run(qs_ep *client, qs_ep *server, SSL_CTX *cctx, SSL_CTX *sctx,
                 const qs_opts *o) {
  qs_result r = {0};
  if (o->send_bytes > QS_MAX_SEND) die("send_bytes within QS_MAX_SEND");
  payload_init();
  memset(client, 0, sizeof *client);
  memset(server, 0, sizeof *server);
  sim.rng = (o->seed + 1) * 0x9E3779B97F4A7C15u; /* spread small seeds */
  if (sim.rng == 0) sim.rng = 1;
  sim.opts = o;
  sim.result = &r;
  sim.queued = 0;
  uint64_t start = sim.now;
  client_init(client, cctx, o);

  int64_t stream = -1;
  size_t off = 0;
  int updated = !o->update_key;
  for (long ev = 0; o->max_events < 0 || ev < o->max_events; ev++) {
    if (client->hs_done && ep_live(client)) {
      if (stream < 0 && o->send_bytes > 0 &&
          ngtcp2_conn_open_bidi_stream(client->conn, &stream, NULL) != 0)
        stream = -1; /* the server's stream limit has not arrived yet */
      /* Refused until the handshake is confirmed; ask again next time. */
      if (!updated && server->rx_bytes > o->send_bytes / 3 &&
          ngtcp2_conn_initiate_key_update(client->conn, sim.now) == 0)
        updated = 1;
    }
    ep_write(client, stream, &off, o->send_bytes);
    ep_write(server, -1, NULL, 0);

    if (o->send_bytes > 0 ? server->fin && server->rx_bytes == o->send_bytes
                          : client->hs_done && server->hs_done) {
      r.done = 1;
      break;
    }

    int d = next_datagram();
    uint64_t t = d >= 0 ? sim.queue[d].arrives : UINT64_MAX;
    int timer = 0;
    qs_ep *ends[] = {client, server};
    for (int i = 0; i < 2; i++) {
      if (!ep_live(ends[i])) continue;
      uint64_t x = ngtcp2_conn_get_expiry(ends[i]->conn);
      if (x < t) { t = x; timer = 1; }
    }
    if (t == UINT64_MAX || t > start + RUN_LIMIT) break; /* nothing left to happen */
    if (t > sim.now) sim.now = t;

    if (timer) {
      for (int i = 0; i < 2; i++) {
        if (!ep_live(ends[i]) || ngtcp2_conn_get_expiry(ends[i]->conn) > sim.now) continue;
        int rv = ngtcp2_conn_handle_expiry(ends[i]->conn, sim.now);
        if (rv != 0) ep_fail(ends[i], rv);
      }
      continue;
    }
    datagram got = sim.queue[d];
    sim.queue[d] = sim.queue[--sim.queued];
    if (got.to_server) qs_server_datagram(server, sctx, got.data, got.len);
    else if (ep_live(client)) ep_read(client, got.data, got.len);
  }
  r.elapsed_ms = (sim.now - start) / MS;
  sim.opts = NULL;
  sim.result = NULL;
  return r;
}

/* ── TLS contexts ─────────────────────────────────────────────────────── */

#define GROUPS "X25519MLKEM768:X25519:P-256"

static int select_alpn(SSL *ssl, const unsigned char **out, unsigned char *outlen,
                       const unsigned char *in, unsigned inlen, void *arg) {
  static const unsigned char ours[] = "\x05march";
  (void)ssl; (void)arg;
  return SSL_select_next_proto((unsigned char **)out, outlen, ours, sizeof ours - 1,
                               in, inlen) == OPENSSL_NPN_NEGOTIATED
             ? SSL_TLSEXT_ERR_OK
             : SSL_TLSEXT_ERR_ALERT_FATAL;
}

static void add_names(X509 *x, int count) {
  static const char one[] = "DNS:h00000.padding.example.test,";
  char *san = malloc((size_t)count * sizeof one + 1), *p = san;
  if (!san) die("malloc");
  for (int i = 0; i < count; i++)
    p += snprintf(p, sizeof one + 1, "%sDNS:h%05d.padding.example.test", i ? "," : "", i);
  X509_EXTENSION *ext = X509V3_EXT_conf_nid(NULL, NULL, NID_subject_alt_name, san);
  if (!ext || X509_add_ext(x, ext, -1) != 1) die("subjectAltName");
  X509_EXTENSION_free(ext);
  free(san);
}

SSL_CTX *qs_server_ctx(int extra_names, const char *groups) {
  SSL_CTX *ctx = SSL_CTX_new(TLS_server_method());
  EVP_PKEY *key = EVP_EC_gen("P-256");
  X509 *x = X509_new();
  if (!ctx || !key || !x) die("server context");
  SSL_CTX_set_alpn_select_cb(ctx, select_alpn, NULL);
  if (SSL_CTX_set1_groups_list(ctx, groups ? groups : GROUPS) != 1) die("groups");
  X509_set_version(x, 2);
  ASN1_INTEGER_set(X509_get_serialNumber(x), 1);
  X509_gmtime_adj(X509_getm_notBefore(x), -86400);
  X509_gmtime_adj(X509_getm_notAfter(x), 86400);
  X509_set_pubkey(x, key);
  X509_NAME *name = X509_NAME_new();
  X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC,
                             (const unsigned char *)"localhost", -1, -1, 0);
  X509_set_subject_name(x, name);
  X509_set_issuer_name(x, name);
  X509_NAME_free(name);
  if (extra_names > 0) add_names(x, extra_names);
  if (X509_sign(x, key, EVP_sha256()) == 0) die("X509_sign");
  if (SSL_CTX_use_certificate(ctx, x) != 1 || SSL_CTX_use_PrivateKey(ctx, key) != 1)
    die("certificate");
  X509_free(x);
  EVP_PKEY_free(key);
  return ctx;
}

SSL_CTX *qs_client_ctx(int verify_peer) {
  SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
  if (!ctx || SSL_CTX_set1_groups_list(ctx, GROUPS) != 1) die("client context");
  SSL_CTX_set_verify(ctx, verify_peer ? SSL_VERIFY_PEER : SSL_VERIFY_NONE, NULL);
  return ctx;
}
