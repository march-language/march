/* runtime/march_quic_engine.c on a simulated network: a client endpoint and a
 * server endpoint in one process.  Time is an input, and loss, duplication,
 * reordering and delay come from a seed.  scripts/quic-tls-test.sh --engine
 * builds and runs it. */
#include "march_quic_engine.h"
#include "quic_sim.h" /* qs_server_ctx, qs_client_ctx */

#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(c) do { if (!(c)) { \
  fprintf(stderr, "  %s:%d: %s\n", __FILE__, __LINE__, #c); return 1; } } while (0)
#define MUST(c) do { if (!(c)) { \
  fprintf(stderr, "test_quic_engine: %s:%d: %s\n", __FILE__, __LINE__, #c); abort(); } } while (0)

/* ── The network ──────────────────────────────────────────────────────── */

enum { CLIENT, SERVER };
#define CLIENT_PORT 1000
#define SERVER_PORT 443
#define NET_MAX 8192
#define STREAMS 256

typedef struct { uint8_t data[1500]; size_t n; uint64_t at; mq_path_t path; int to; } packet;

typedef struct { /* one stream, as the test's program sees it */
  int64_t id;
  uint64_t rx, tx, want_tx;
  int fin_sent, fin_rx, reset, stopped, echo;
  uint64_t code;
} strm;

typedef struct { /* one connection's program */
  mq_conn_t *c;
  int side, connected, closed, opened, writable, stopped, no_read; /* 1: nothing; 2: every other stream */
  mq_close_kind why;
  uint64_t code;
  char reason[64];
  strm s[STREAMS];
  int ns;
} app;

static struct {
  uint64_t now, rng;
  mq_endpoint_t *ep[2];
  int loss, dup, jitter_ms;
  int nat_port;         /* the client's port as the server sees it */
  int cut;              /* bit SIDE: nothing that side sends arrives */
  packet q[NET_MAX];
  int nq;
  long sent[2];
  size_t bytes[2];
  uint8_t last[2][1500]; size_t last_n[2]; /* the last datagram each side sent */
  size_t peak;          /* most bytes the server endpoint ever buffered */
  int swap_first;       /* deliver the client's second datagram before its first */
  mq_conn_t *fed[2];    /* what the last mq_feed returned */
  app *cl, *sv;         /* the connections under test */
  app *(*on_accept)(mq_conn_t *c);
  int hold_accept;      /* the server's host is slow to accept */
  mq_endpoint_t *beside; /* another shard on the server's address: once the client
                          * has moved, the kernel gives it the client's packets */
  int first_bytes;      /* of the client's short packets' connection IDs: how many differ */
  uint8_t first_seen[256];
} net;

static SSL_CTX *sctx, *cctx;

static uint32_t rnd(void) {
  net.rng ^= net.rng << 13; net.rng ^= net.rng >> 7; net.rng ^= net.rng << 17;
  return (uint32_t)(net.rng >> 16);
}
static int chance(int pct) { return (int)(rnd() % 100) < pct; }

static void set_addr(struct sockaddr_storage *a, socklen_t *len, int port) {
  struct sockaddr_in *in = (struct sockaddr_in *)a;
  memset(a, 0, sizeof *a);
  in->sin_family = AF_INET;
  in->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  in->sin_port = htons((uint16_t)port);
  *len = sizeof *in;
}
static int port_of(const struct sockaddr_storage *a) {
  return ntohs(((const struct sockaddr_in *)a)->sin_port);
}
static mq_path_t path_from(int side) {
  mq_path_t p;
  memset(&p, 0, sizeof p);
  set_addr(&p.local, &p.local_len, side == CLIENT ? CLIENT_PORT : SERVER_PORT);
  set_addr(&p.remote, &p.remote_len, side == CLIENT ? SERVER_PORT : CLIENT_PORT);
  return p;
}

static void put(const uint8_t *b, size_t n, int to, const mq_path_t *path, uint64_t at) {
  MUST(net.nq < NET_MAX);
  packet *k = &net.q[net.nq++];
  memcpy(k->data, b, n);
  k->n = n; k->to = to; k->path = *path; k->at = at;
}

static void transmit(int from, const mq_path_t *sent, const uint8_t *b, size_t n) {
  net.sent[from]++;
  net.bytes[from] += n;
  if (from == CLIENT && !(b[0] & 0x80) && !net.first_seen[b[1]]) { net.first_seen[b[1]] = 1; net.first_bytes++; }
  memcpy(net.last[from], b, n); net.last_n[from] = n;
  if (net.cut & (1 << from) || chance(net.loss)) return;
  mq_path_t p = path_from(!from);
  if (from == CLIENT) set_addr(&p.remote, &p.remote_len, net.nat_port);
  else if (port_of(&sent->remote) != net.nat_port) return; /* the old mapping is gone */
  uint64_t at = net.now + 10 * MQ_MS;
  if (net.jitter_ms) at += rnd() % (uint32_t)net.jitter_ms * MQ_MS;
  if (net.swap_first && from == CLIENT && net.sent[CLIENT] == 1) at += 5 * MQ_MS;
  put(b, n, !from, &p, at);
  if (chance(net.dup)) put(b, n, !from, &p, at + 3 * MQ_MS);
}

/* The engine is built to seal packets through this.  While [forge] is set, a
 * full-sized 1-RTT packet goes out with frames of the test's choosing: what a
 * hostile client, which has the keys, can do.  [forge] fills exactly n bytes. */
static void (*forge)(uint8_t *frames, size_t n);
static int forge_long; /* Initial and Handshake packets too */
/* Blank the NEW_CONNECTION_ID frames in what is sent: a client that has forged
 * the retirement of its IDs would take the new ones for too many. */
static int hide_new_ids;
static void blank_new_ids(uint8_t *f, size_t n) {
  enum { ID = 16, LEN = 4 + ID + 16 }; /* type, sequence, retire prior to, length; ID; token */
  for (size_t i = 0; i + LEN <= n; i++)
    if (f[i] == 0x18 && f[i + 1] < 64 && f[i + 2] == 0 && f[i + 3] == ID) { memset(f + i, 0, LEN); i += LEN - 1; }
}
/* The spare IDs the server gives its client, taken from its NEW_CONNECTION_ID frames. */
static int sender;
static struct { int on, n; uint8_t id[32][16]; } spare;
static void note_new_ids(const uint8_t *f, size_t n) {
  for (size_t i = 0; i + 36 <= n; i++)
    if (f[i] == 0x18 && f[i + 1] < 64 && f[i + 2] == 0 && f[i + 3] == 16) {
      if (spare.n < 32) memcpy(spare.id[spare.n++], f + i + 4, 16);
      i += 35;
    }
}
int mq_test_encrypt(uint8_t *dest, const ngtcp2_crypto_aead *aead, const ngtcp2_crypto_aead_ctx *ctx,
                    const uint8_t *plain, size_t n, const uint8_t *nonce, size_t noncelen,
                    const uint8_t *aad, size_t aadlen);
int mq_test_encrypt(uint8_t *dest, const ngtcp2_crypto_aead *aead, const ngtcp2_crypto_aead_ctx *ctx,
                    const uint8_t *plain, size_t n, const uint8_t *nonce, size_t noncelen,
                    const uint8_t *aad, size_t aadlen) {
  uint8_t mine[1500];
  if (spare.on && sender == SERVER && !(aad[0] & 0x80)) note_new_ids(plain, n);
  if (forge && n >= 1000 && n <= sizeof mine && (forge_long || !(aad[0] & 0x80))) {
    memset(mine, 0, n); /* PADDING */
    forge(mine, n);
    plain = mine;
  } else if (hide_new_ids && n <= sizeof mine && !(aad[0] & 0x80)) {
    memcpy(mine, plain, n);
    blank_new_ids(mine, n);
    plain = mine;
  }
  return ngtcp2_crypto_encrypt_cb(dest, aead, ctx, plain, n, nonce, noncelen, aad, aadlen);
}
static size_t varint(uint8_t *p, uint64_t v) { /* always 8 bytes, or 1 */
  if (v < 64) { p[0] = (uint8_t)v; return 1; }
  for (int i = 0; i < 8; i++) p[i] = (uint8_t)(v >> (56 - 8 * i));
  p[0] |= 0xc0;
  return 8;
}

/* ── The program at each end ──────────────────────────────────────────── */

static uint8_t pat(int64_t id, uint64_t i) { return (uint8_t)(i * 31 + (uint64_t)id * 7 + (i >> 8)); }

static strm *find(app *a, int64_t id) {
  for (int i = 0; i < a->ns; i++) if (a->s[i].id == id) return &a->s[i];
  MUST(a->ns < STREAMS);
  strm *s = &a->s[a->ns++];
  memset(s, 0, sizeof *s);
  s->id = id;
  return s;
}

static void push(app *a, strm *s) {
  uint8_t b[4096];
  uint64_t limit = s->echo ? s->rx : s->want_tx;
  while (s->tx < limit) {
    size_t n = limit - s->tx < sizeof b ? (size_t)(limit - s->tx) : sizeof b, took = 0;
    for (size_t i = 0; i < n; i++) b[i] = pat(s->id, s->tx + i);
    if (mq_stream_write(a->c, s->id, b, n, &took, &s->code) != MQ_OK) return;
    s->tx += took;
    if (took < n) return;
  }
  if (!s->fin_sent && (s->echo ? s->fin_rx : s->want_tx > 0) &&
      mq_stream_finish(a->c, s->id) == MQ_OK) s->fin_sent = 1;
}

static void pull(app *a, strm *s) {
  uint8_t b[3000];
  size_t got;
  mq_rc rc;
  if (a->no_read == 1 || (a->no_read == 2 && (s->id >> 2) & 1)) return;
  while ((rc = mq_stream_read(a->c, s->id, b, sizeof b, &got, &s->code)) == MQ_OK) {
    MUST(got > 0);
    for (size_t i = 0; i < got; i++) MUST(b[i] == pat(s->id, s->rx + i));
    s->rx += got;
  }
  if (rc == MQ_FIN) s->fin_rx = 1;
  if (rc == MQ_RESET) s->reset = 1;
}

static int echo_all = 1;

static void collect(app *a) {
  mq_event_t ev;
  while (mq_conn_event(a->c, &ev)) {
    MUST(!a->closed); /* MQ_EV_CLOSED is the last */
    switch (ev.kind) {
    case MQ_EV_CONNECTED: a->connected++; break;
    case MQ_EV_OPENED: {
      a->opened++;
      strm *s = find(a, ev.stream);
      s->echo = echo_all && !(ev.stream & 2);
      break;
    }
    case MQ_EV_READABLE: { strm *s = find(a, ev.stream); pull(a, s); if (s->echo) push(a, s); break; }
    case MQ_EV_WRITABLE: a->writable++; push(a, find(a, ev.stream)); break;
    case MQ_EV_STOPPED: { strm *s = find(a, ev.stream); a->stopped++; s->stopped = 1; s->code = ev.code; break; }
    case MQ_EV_STREAMS: break;
    case MQ_EV_CLOSED: {
      const char *why = NULL;
      a->closed = 1;
      a->why = mq_conn_closed(a->c, &a->code, &why);
      MUST(a->why != MQ_OPEN);
      snprintf(a->reason, sizeof a->reason, "%s", why ? why : "");
      break;
    }
    default: MUST(!"unknown event");
    }
  }
}

static void (*collector)(app *a) = collect;

static app *accept_one(mq_conn_t *c) {
  if (net.sv->c) return NULL;
  net.sv->c = c;
  net.sv->side = SERVER;
  return net.sv;
}

static void flush_conn(int side, mq_conn_t *c) {
  uint8_t b[MQ_MAX_DATAGRAM], ecn;
  mq_path_t p;
  size_t n;
  sender = side;
  while ((n = mq_conn_send(c, &p, &ecn, b, net.now)) > 0) transmit(side, &p, b, n);
}

/* Everything both hosts do between two moments. */
static void settle(void) {
  uint8_t b[MQ_MAX_DATAGRAM];
  mq_path_t p;
  size_t n;
  mq_conn_t *c;
  if (net.ep[SERVER] && !net.hold_accept)
    while ((c = mq_accept(net.ep[SERVER])))
      MUST(net.on_accept(c));
  app *as[2] = {net.cl, net.sv};
  for (int i = 0; i < 2; i++) if (as[i] && as[i]->c) { collector(as[i]); flush_conn(i, as[i]->c); }
  for (int i = 0; i < 2; i++)
    if (net.ep[i]) while ((n = mq_endpoint_send(net.ep[i], &p, b)) > 0) transmit(i, &p, b, n);
  if (net.ep[SERVER]) {
    mq_endpoint_stats_t st;
    mq_endpoint_stats(net.ep[SERVER], &st);
    if (st.buffered > net.peak) net.peak = st.buffered;
  }
}

static int tick_held(void);
static mq_conn_t *passed_conn; /* that a packet passed on by net.beside belonged to */
/* One arrival or deadline.  0: nothing is left to happen before [end]. */
static int step(uint64_t end) {
  int best = -1, who = -1;
  settle();
  for (int i = 0; i < net.nq; i++) if (best < 0 || net.q[i].at < net.q[best].at) best = i;
  uint64_t t = best >= 0 ? net.q[best].at : MQ_NEVER;
  for (int i = 0; i < 2; i++) {
    uint64_t d = net.ep[i] ? mq_endpoint_deadline(net.ep[i]) : MQ_NEVER;
    if (d < t) { t = d; who = i; }
  }
  if (t == MQ_NEVER || t > end) { if (end > net.now && end != MQ_NEVER) net.now = end; return 0; }
  if (t > net.now) net.now = t;
  mq_conn_t *c;
  if (who >= 0) {
    int guard = 0;
    while ((c = mq_tick(net.ep[who], net.now))) { MUST(guard++ < 100000 && !tick_held()); flush_conn(who, c); }
    MUST(!tick_held());
    return 1;
  }
  packet k = net.q[best];
  net.q[best] = net.q[--net.nq];
  if (net.ep[k.to]) {
    uint8_t *exact = malloc(k.n ? k.n : 1); /* so ASAN sees an overread */
    memcpy(exact, k.data, k.n);
    mq_endpoint_t *at = net.beside && k.to == SERVER && port_of(&k.path.remote) != CLIENT_PORT ? net.beside : net.ep[k.to];
    c = mq_feed(at, &k.path, 0, exact, k.n, net.now);
    if (at != net.ep[k.to]) { MUST(!c); c = passed_conn; passed_conn = NULL; }
    free(exact);
    MUST(!tick_held());
    net.fed[k.to] = c;
    if (c) flush_conn(k.to, c);
  }
  return 1;
}

#define RUN_UNTIL(cond, ms) do { \
  uint64_t end_ = net.now + (uint64_t)(ms) * MQ_MS; \
  while (settle(), !(cond) && step(end_)) {} } while (0)

static mq_endpoint_stats_t stats(int side) {
  mq_endpoint_stats_t st;
  mq_endpoint_stats(net.ep[side], &st);
  return st;
}
static app the_client, the_server;

/* Every case runs with these: each lock is released before the next is taken,
 * the endpoint's comes last, and nothing is held when a call returns. */
static mq_conn_t *conn_held;
static int ep_held;
static void t_lock(void *u) { (void)u; MUST(!ep_held); ep_held = 1; }
static void t_unlock(void *u) { (void)u; MUST(ep_held); ep_held = 0; }
static void t_conn_lock(void *u, mq_conn_t *c) { (void)u; MUST(!conn_held && !ep_held); conn_held = c; }
static void t_conn_unlock(void *u, mq_conn_t *c) { (void)u; MUST(conn_held == c && !ep_held); conn_held = NULL; }
static int tick_held(void) { return conn_held || ep_held; }
static void hooks(mq_config_t *g) {
  g->lock = t_lock; g->unlock = t_unlock; g->conn_lock = t_conn_lock; g->conn_unlock = t_conn_unlock;
}

static void setup(uint64_t seed, const mq_config_t *server, const mq_config_t *client) {
  mq_config_t d;
  memset(&net, 0, sizeof net);
  memset(&the_client, 0, sizeof the_client);
  memset(&the_server, 0, sizeof the_server);
  net.rng = (seed + 1) * 0x9E3779B97F4A7C15u;
  net.now = 1000000 * MQ_MS;
  net.nat_port = CLIENT_PORT;
  net.cl = &the_client; net.sv = &the_server;
  net.on_accept = accept_one;
  echo_all = 1;
  MUST(mq_config_default(&d) == 0);
  mq_config_t s = server ? *server : d, c = client ? *client : d;
  conn_held = NULL; ep_held = 0;
  hooks(&s); hooks(&c);
  net.ep[CLIENT] = mq_endpoint_new(&c);
  s.server_ctx = sctx;
  net.ep[SERVER] = mq_endpoint_new(&s);
  MUST(net.ep[CLIENT] && net.ep[SERVER]);
}

static mq_conn_t *dial(void) {
  SSL *ssl = SSL_new(cctx);
  mq_path_t p = path_from(CLIENT);
  MUST(ssl && SSL_set_alpn_protos(ssl, (const unsigned char *)"\x05march", 6) == 0);
  MUST(SSL_set_tlsext_host_name(ssl, "localhost") == 1);
  return mq_connect(net.ep[CLIENT], ssl, &p, net.now);
}
static void dial_main(void) { MUST((the_client.c = dial())); the_client.side = CLIENT; }

static app *accept_and_free(mq_conn_t *c) { /* one whose handshake ends during teardown */
  mq_conn_free(c, net.now);
  return &the_server;
}
/* Free both connections, let late packets drain, and check nothing is held. */
static int teardown(void) {
  app *as[2] = {&the_client, &the_server};
  for (int i = 0; i < 2; i++) if (as[i]->c) { mq_conn_free(as[i]->c, net.now); as[i]->c = NULL; }
  net.cl = net.sv = NULL;
  net.on_accept = accept_and_free;
  RUN_UNTIL(0, 120000);
  for (int i = 0; i < 2; i++) {
    mq_endpoint_stats_t st;
    mq_endpoint_stats(net.ep[i], &st);
    CHECK(st.buffered == 0 && st.half_open == 0);
    CHECK(st.conns == 0);
    mq_endpoint_free(net.ep[i]);
    net.ep[i] = NULL;
  }
  return 0;
}
static int open_pair(void) {
  dial_main();
  RUN_UNTIL(the_client.connected && the_server.connected, 60000);
  CHECK(the_client.connected == 1 && the_server.connected == 1);
  return 0;
}
static strm *client_stream(int uni, uint64_t bytes) {
  int64_t id;
  if (mq_stream_open(the_client.c, uni, &id) != MQ_OK) return NULL;
  strm *s = find(&the_client, id);
  s->want_tx = bytes;
  push(&the_client, s);
  return s;
}

/* ── Cases: the protocol ──────────────────────────────────────────────── */

static int case_handshake(uint64_t seed) {
  setup(seed, NULL, NULL);
  CHECK(open_pair() == 0);
  const unsigned char *alpn; unsigned n;
  SSL_get0_alpn_selected(mq_conn_ssl(the_server.c), &alpn, &n);
  CHECK(n == 5 && memcmp(alpn, "march", 5) == 0);
  CHECK(mq_conn_established(the_client.c) && mq_conn_established(the_server.c));
  mq_path_t p;
  mq_conn_path(the_server.c, &p);
  CHECK(port_of(&p.remote) == CLIENT_PORT);
  return teardown();
}

#define ECHO_STREAMS 10
#define ECHO_BYTES 65536
static int echo_done(void) {
  if (the_client.ns < ECHO_STREAMS) return 0;
  for (int i = 0; i < ECHO_STREAMS; i++) if (!the_client.s[i].fin_rx) return 0;
  return 1;
}
static int echo_run(uint64_t seed, int loss) {
  mq_config_t cfg;
  MUST(mq_config_default(&cfg) == 0);
  /* Loss can stall a handshake for long; the limits have their own cases. */
  cfg.idle_timeout = cfg.handshake_timeout = 3600000 * MQ_MS;
  setup(seed, &cfg, &cfg);
  net.loss = loss; net.dup = loss / 2; net.jitter_ms = loss ? 8 : 0;
  dial_main();
  RUN_UNTIL(the_client.connected, 3000000);
  CHECK(the_client.connected);
  for (int i = 0; i < ECHO_STREAMS; i++) CHECK(client_stream(0, ECHO_BYTES) != NULL);
  RUN_UNTIL(echo_done() || the_client.closed, 3000000);
  CHECK(!the_client.closed && echo_done());
  for (int i = 0; i < ECHO_STREAMS; i++) CHECK(the_client.s[i].rx == ECHO_BYTES);
  net.loss = 0;
  return teardown();
}
static int case_echo(uint64_t seed) { return echo_run(seed, 0); }
static int case_echo_loss(uint64_t seed) { return echo_run(seed, 1 + (int)(seed % 10)); }

static int case_uni(uint64_t seed) {
  setup(seed, NULL, NULL);
  CHECK(open_pair() == 0);
  strm *s = client_stream(1, 100000);
  CHECK(s && (s->id & 2));
  uint8_t b[8]; size_t got; uint64_t code;
  CHECK(mq_stream_read(the_client.c, s->id, b, sizeof b, &got, &code) == MQ_CLOSED);
  RUN_UNTIL(the_server.ns && the_server.s[0].fin_rx, 60000);
  CHECK(the_server.opened == 1 && the_server.s[0].rx == 100000);
  CHECK(mq_stream_write(the_server.c, s->id, b, 1, &got, &code) == MQ_CLOSED);
  /* And from the server, which never sees the client open anything. */
  int64_t id;
  CHECK(mq_stream_open(the_server.c, 1, &id) == MQ_OK);
  strm *t = find(&the_server, id);
  t->want_tx = 5000;
  push(&the_server, t);
  RUN_UNTIL(the_client.opened, 60000);
  RUN_UNTIL(find(&the_client, id)->fin_rx, 60000);
  CHECK(find(&the_client, id)->rx == 5000);
  return teardown();
}

/* More streams than the limit, one after another: credit comes back. */
static int case_many_streams(uint64_t seed) {
  mq_config_t cfg;
  MUST(mq_config_default(&cfg) == 0);
  cfg.max_streams_bidi = 4;
  setup(seed, &cfg, NULL);
  CHECK(open_pair() == 0);
  int done = 0, refused = 0;
  for (int i = 0; i < 40; i++) {
    int64_t id;
    mq_rc rc;
    while ((rc = mq_stream_open(the_client.c, 0, &id)) == MQ_AGAIN) {
      uint64_t was = net.now;
      refused++;
      CHECK(step(net.now + 1000 * MQ_MS) || net.now > was);
      CHECK(net.now < 2000000 * MQ_MS);
    }
    CHECK(rc == MQ_OK);
    strm *s = find(&the_client, id);
    s->want_tx = 100;
    push(&the_client, s);
  }
  RUN_UNTIL(0, 2000);
  for (int i = 0; i < 40; i++) done += the_client.s[i].fin_rx;
  CHECK(done == 40 && refused > 0);
  return teardown();
}

static int case_reset(uint64_t seed) {
  setup(seed, NULL, NULL);
  echo_all = 0;
  CHECK(open_pair() == 0);
  int64_t id; size_t took; uint64_t code;
  CHECK(mq_stream_open(the_client.c, 0, &id) == MQ_OK);
  CHECK(mq_stream_write(the_client.c, id, (const uint8_t *)"", 0, &took, &code) == MQ_OK);
  uint8_t b[100];
  for (int i = 0; i < 100; i++) b[i] = pat(id, (uint64_t)i);
  CHECK(mq_stream_write(the_client.c, id, b, 100, &took, &code) == MQ_OK && took == 100);
  RUN_UNTIL(the_server.ns && the_server.s[0].rx == 100, 60000);
  CHECK(mq_stream_reset(the_client.c, id, 77) == MQ_OK);
  CHECK(mq_stream_write(the_client.c, id, b, 1, &took, &code) == MQ_CLOSED);
  RUN_UNTIL(the_server.s[0].reset, 60000);
  CHECK(the_server.s[0].reset && the_server.s[0].code == 77);
  return teardown();
}

/* The peer stops a stream that still has data queued. */
static int case_stop(uint64_t seed) {
  setup(seed, NULL, NULL);
  echo_all = 0;
  CHECK(open_pair() == 0);
  the_server.no_read = 1;
  strm *s = client_stream(0, 4 << 20);
  CHECK(s != NULL);
  RUN_UNTIL(the_server.ns, 60000);
  RUN_UNTIL(0, 1000);
  CHECK(mq_stream_stop(the_server.c, s->id, 55) == MQ_OK);
  RUN_UNTIL(the_client.stopped, 60000);
  CHECK(s->stopped && s->code == 55);
  uint8_t b[1] = {0}; size_t took; uint64_t code = 0;
  CHECK(mq_stream_write(the_client.c, s->id, b, 1, &took, &code) == MQ_STOPPED && code == 55);
  /* ngtcp2 may refer to the queued bytes until the stream closes, which takes
   * the other direction too. */
  CHECK(mq_stream_finish(the_server.c, s->id) == MQ_OK);
  RUN_UNTIL(s->fin_rx, 60000);
  RUN_UNTIL(0, 1000);
  mq_endpoint_stats_t st;
  mq_endpoint_stats(net.ep[CLIENT], &st);
  CHECK(st.buffered == 0);
  return teardown();
}

static int case_close_code(uint64_t seed) {
  setup(seed, NULL, NULL);
  CHECK(open_pair() == 0);
  CHECK(client_stream(0, 1 << 20) != NULL); /* with data still queued */
  mq_conn_close(the_client.c, 42, "bye now", 7, net.now);
  RUN_UNTIL(the_server.closed && the_client.closed, 60000);
  CHECK(the_server.why == MQ_CLOSED_PEER && the_server.code == 42);
  CHECK(strcmp(the_server.reason, "bye now") == 0);
  CHECK(the_client.why == MQ_CLOSED_LOCAL && the_client.code == 42);
  size_t took; uint64_t code; int64_t id;
  CHECK(mq_stream_write(the_client.c, 0, (const uint8_t *)"x", 1, &took, &code) == MQ_CLOSED);
  CHECK(mq_stream_open(the_server.c, 0, &id) == MQ_CLOSED);
  return teardown();
}

/* The peer finishes a stream and closes: the end of it can still be read, and
 * one it had not finished cannot. */
static int case_read_after_close(uint64_t seed) {
  setup(seed, NULL, NULL);
  echo_all = 0;
  CHECK(open_pair() == 0);
  the_server.no_read = 1;
  strm *whole = client_stream(1, 50000), *half = client_stream(1, 50000), *both = client_stream(0, 100);
  CHECK(whole && half && both && whole->fin_sent && both->fin_sent);
  int64_t open_id;
  size_t took, got; uint64_t code; uint8_t b[64];
  CHECK(mq_stream_open(the_client.c, 1, &open_id) == MQ_OK);
  CHECK(mq_stream_write(the_client.c, open_id, (const uint8_t *)"abc", 3, &took, &code) == MQ_OK && took == 3);
  RUN_UNTIL(the_server.opened == 4, 60000);
  RUN_UNTIL(0, 500); /* all of it arrives */
  CHECK(mq_conn_streams(the_client.c) == 2); /* [both], which the server has not ended, and the open one */
  mq_conn_close(the_client.c, 0, "", 0, net.now);
  RUN_UNTIL(the_server.closed, 60000);
  CHECK(the_server.why == MQ_CLOSED_PEER);
  CHECK(mq_conn_streams(the_server.c) == 3);
  CHECK(mq_stream_read(the_server.c, open_id, b, sizeof b, &got, &code) == MQ_CLOSED);
  CHECK(mq_stream_write(the_server.c, both->id, b, 1, &took, &code) == MQ_CLOSED);
  the_server.no_read = 0;
  strm *r = find(&the_server, whole->id);
  pull(&the_server, r);
  CHECK(r->rx == 50000 && r->fin_rx);
  CHECK(mq_stream_stop(the_server.c, half->id, 0) == MQ_OK);
  CHECK(mq_stream_read(the_server.c, half->id, b, sizeof b, &got, &code) == MQ_CLOSED);
  CHECK(mq_conn_streams(the_server.c) == 1); /* [both], left for teardown to free */
  return teardown();
}

/* Opened, finished and closed before the host has looked once. */
static int case_close_at_once(uint64_t seed) {
  setup(seed, NULL, NULL);
  echo_all = 0;
  CHECK(open_pair() == 0);
  RUN_UNTIL(0, 200);
  mq_conn_t *sv = the_server.c;
  static int mark_;
  the_server.c = NULL; /* nobody collects */
  strm *s = client_stream(1, 500);
  CHECK(s && s->fin_sent);
  RUN_UNTIL(0, 200);
  mq_conn_close(the_client.c, 0, "", 0, net.now);
  RUN_UNTIL(0, 200);
  the_server.c = sv;
  CHECK(mq_stream_set_user(sv, s->id, &mark_) == 1 && mq_stream_set_user(sv, s->id + 4, &mark_) == 0);
  mq_event_t ev;
  CHECK(mq_conn_event(sv, &ev) && ev.kind == MQ_EV_OPENED && ev.stream == s->id && ev.user == &mark_);
  collect(&the_server);
  CHECK(the_server.closed && find(&the_server, s->id)->fin_rx && mq_conn_streams(sv) == 0);
  return teardown();
}

/* mq_endpoint_refuse: a new connection hears so at once, an old one goes on. */
static int case_refuse(uint64_t seed) {
  setup(seed, NULL, NULL);
  CHECK(open_pair() == 0);
  mq_endpoint_refuse(net.ep[SERVER]);
  static app late;
  memset(&late, 0, sizeof late);
  late.c = dial();
  uint64_t from = net.now;
  mq_event_t ev = {0};
  for (; ev.kind != MQ_EV_CLOSED && net.now - from < 60000 * MQ_MS; mq_conn_event(late.c, &ev)) {
    flush_conn(CLIENT, late.c);
    RUN_UNTIL(0, 1);
  }
  CHECK(ev.kind == MQ_EV_CLOSED && net.now - from < 1000 * MQ_MS);
  uint64_t code;
  CHECK(mq_conn_closed(late.c, &code, NULL) == MQ_CLOSED_TRANSPORT && code == NGTCP2_CONNECTION_REFUSED);
  mq_conn_free(late.c, net.now);
  strm *s = client_stream(0, 5000);
  RUN_UNTIL(s->fin_rx, 60000);
  mq_conn_stats_t st;
  mq_conn_stats(the_client.c, &st);
  CHECK(s->rx == 5000 && st.rtt > 0 && st.bytes_sent > 5000 && st.pkts_recv > 0);
  return teardown();
}

/* A close whose packet is lost is said again when the peer keeps talking. */
static int case_close_lost(uint64_t seed) {
  setup(seed, NULL, NULL);
  CHECK(open_pair() == 0);
  RUN_UNTIL(0, 200);
  CHECK(client_stream(0, 100000) != NULL);
  net.cut = 1 << SERVER;
  mq_conn_close(the_server.c, 9, "", 0, net.now);
  settle();
  mq_conn_free(the_server.c, net.now); /* the host lets go at once */
  the_server.c = NULL;
  net.cut = 0;
  uint64_t from = net.now;
  RUN_UNTIL(the_client.closed, 60000);
  CHECK(the_client.why == MQ_CLOSED_PEER && the_client.code == 9);
  CHECK(net.now - from < 1000 * MQ_MS);
  return teardown();
}

static int case_idle(uint64_t seed) {
  setup(seed, NULL, NULL);
  CHECK(open_pair() == 0);
  RUN_UNTIL(0, 500);
  uint64_t from = net.now;
  net.cut = 3;
  RUN_UNTIL(the_client.closed && the_server.closed, 120000);
  CHECK(the_client.why == MQ_CLOSED_IDLE && the_server.why == MQ_CLOSED_IDLE);
  CHECK(net.now - from <= 31000 * MQ_MS);
  return teardown();
}

static int case_handshake_timeout(uint64_t seed) {
  setup(seed, NULL, NULL);
  net.cut = 1 << SERVER;
  dial_main();
  uint64_t from = net.now;
  RUN_UNTIL(the_client.closed, 120000);
  CHECK(the_client.why == MQ_CLOSED_HANDSHAKE && !the_client.connected);
  CHECK(net.now - from <= 11000 * MQ_MS);
  CHECK(the_server.c == NULL); /* never offered to the host */
  return teardown();
}

static int case_bad_alpn(uint64_t seed) {
  setup(seed, NULL, NULL);
  SSL *ssl = SSL_new(cctx);
  mq_path_t p = path_from(CLIENT);
  MUST(SSL_set_alpn_protos(ssl, (const unsigned char *)"\x05other", 6) == 0);
  CHECK((the_client.c = mq_connect(net.ep[CLIENT], ssl, &p, net.now)));
  RUN_UNTIL(the_client.closed, 60000);
  CHECK(the_client.why == MQ_CLOSED_TRANSPORT && the_client.code == 0x100 + 120);
  CHECK(the_server.c == NULL);
  return teardown();
}

/* A full send buffer takes nothing more, and says when there is room. */
static int case_backpressure(uint64_t seed) {
  mq_config_t cfg;
  MUST(mq_config_default(&cfg) == 0);
  cfg.max_send_buffer = 10000;
  setup(seed, NULL, &cfg);
  CHECK(open_pair() == 0);
  strm *s = client_stream(0, 200000);
  CHECK(s && s->tx == 10000);
  mq_endpoint_stats_t st;
  mq_endpoint_stats(net.ep[CLIENT], &st);
  CHECK(st.buffered >= 10000 && st.buffered < 40000);
  RUN_UNTIL(s->fin_rx, 60000);
  CHECK(s->rx == 200000 && the_client.writable > 0);
  return teardown();
}

/* With room to grow, the buffers follow the congestion window: more is held on a
 * link that carries it, shared by the streams, and no more for a peer that is
 * gone. */
static int case_send_growth(uint64_t seed) {
  mq_config_t cfg, big;
  MUST(mq_config_default(&cfg) == 0 && mq_config_default(&big) == 0);
  cfg.max_send_buffer = 10000;
  cfg.max_send_growth = 400000;
  big.stream_window = big.conn_window = 4 << 20;
  setup(seed, &big, &cfg);
  CHECK(open_pair() == 0);
  strm *s = client_stream(1, 3000000);
  CHECK(s && s->tx >= 10000 && s->tx <= 40000);          /* two initial windows */
  size_t peak = 0;
#define PEAK ({ size_t b = stats(CLIENT).buffered; if (b > peak) peak = b; })
  RUN_UNTIL((PEAK, the_server.ns == 1 && the_server.s[0].fin_rx), 60000);
  CHECK(the_server.s[0].rx == 3000000);
  CHECK(peak > 200000 && peak <= 400000 + 2 * 16384);
  /* Ten streams at once: twice the window between them, or 10,000 each. */
  mq_conn_stats_t st;
  mq_conn_stats(the_client.c, &st);
  net.cut = 3;
  size_t before = stats(CLIENT).buffered, all = 0;
  for (int i = 0; i < 10; i++) { strm *t = client_stream(1, 3000000); CHECK(t); all += t->tx; }
  CHECK(all > 10 * 10000 && all <= 2 * st.cwnd + 10 * 10000);
  /* Nothing is acknowledged any more: nothing is added. */
  before = stats(CLIENT).buffered;
  RUN_UNTIL(the_client.closed, 5000);
  CHECK(stats(CLIENT).buffered <= before);
  return teardown();
}

/* The program does not read: the peer stops at the window, and goes on after. */
static int case_slow_reader(uint64_t seed) {
  setup(seed, NULL, NULL);
  CHECK(open_pair() == 0);
  the_server.no_read = 1;
  for (int i = 0; i < 20; i++) CHECK(client_stream(1, 200000) != NULL);
  RUN_UNTIL(0, 10000);
  CHECK(net.peak >= 1 << 20 && net.peak < (1 << 20) + (1 << 18)); /* conn_window */
  CHECK(!the_server.closed);
  the_server.no_read = 0;
  for (int i = 0; i < the_server.ns; i++) pull(&the_server, &the_server.s[i]);
  int all = 0;
  RUN_UNTIL(({ all = the_server.ns == 20;
               for (int i = 0; i < the_server.ns; i++) all &= the_server.s[i].fin_rx; all; }), 60000);
  CHECK(all);
  return teardown();
}

/* Reading some streams earns credit for those bytes only: what is held for the
 * others stays within the connection's window. */
static int case_partial_reader(uint64_t seed) {
  setup(seed, NULL, NULL);
  CHECK(open_pair() == 0);
  the_server.no_read = 2;
  for (int i = 0; i < 20; i++) CHECK(client_stream(1, 200000) != NULL);
  RUN_UNTIL(0, 10000);
  uint64_t rx = 0;
  for (int i = 0; i < the_server.ns; i++) rx += the_server.s[i].rx;
  CHECK(rx > 500000 && net.peak < (1 << 20) + (1 << 18));
  /* The unread streams have used up the shared window, so all wait; reading
   * them sets everything going again. */
  the_server.no_read = 0;
  for (int i = 0; i < the_server.ns; i++) pull(&the_server, &the_server.s[i]);
  int all = 0;
  RUN_UNTIL(({ all = the_server.ns == 20;
               for (int i = 0; i < the_server.ns; i++) all &= the_server.s[i].fin_rx; all; }), 60000);
  CHECK(all);
  return teardown();
}

/* The second packet of a post-quantum ClientHello first (design, rule 5). */
static int case_early_half(uint64_t seed) {
  setup(seed, NULL, NULL);
  net.swap_first = 1;
  uint64_t from = net.now;
  CHECK(open_pair() == 0);
  CHECK(stats(SERVER).retries == 0); /* held, not sent back to start again */
  CHECK(net.now - from < 60 * MQ_MS); /* about 36; 114 when the client has to send it again */
  return teardown();
}

/* The host frees a connection at any moment; late packets find nothing. */
static int case_freed_early(uint64_t seed) {
  setup(seed, NULL, NULL);
  dial_main();
  for (uint64_t i = 0; i < seed % 40; i++) step(net.now + 1000 * MQ_MS);
  if (the_client.connected) client_stream(0, 300000);
  for (uint64_t i = 0; i < seed / 40 % 20; i++) step(net.now + 1000 * MQ_MS);
  app *a = seed & 1 ? &the_client : &the_server;
  if (a->c) { mq_conn_free(a->c, net.now); a->c = NULL; }
  RUN_UNTIL(0, 40000);
  return teardown();
}

/* ── Cases: limits (design, "Security limits") ────────────────────────── */

#define CFG(name) mq_config_t name; MUST(mq_config_default(&name) == 0)
static app extra[16];
static int nextra;
static app *accept_many(mq_conn_t *c) {
  MUST(nextra < 16);
  memset(&extra[nextra], 0, sizeof *extra);
  extra[nextra].c = c;
  return &extra[nextra++];
}

static int case_retry(uint64_t seed) {
  CFG(cfg);
  cfg.retry_half_open = 0;
  setup(seed, &cfg, NULL);
  CHECK(open_pair() == 0);
  /* One for each packet of the ClientHello: the server remembers neither. */
  CHECK(stats(SERVER).retries >= 1 && stats(SERVER).retries <= 2);
  return teardown();
}
static int token_refused(uint64_t seed, int move, uint64_t timeout) {
  CFG(cfg);
  cfg.retry_half_open = 0;
  if (timeout) cfg.retry_timeout = timeout;
  setup(seed, &cfg, NULL);
  dial_main();
  RUN_UNTIL(stats(SERVER).retries == 1, 1000);
  if (move) net.nat_port = 1001;
  RUN_UNTIL(the_client.closed, 60000);
  CHECK(the_client.why == MQ_CLOSED_TRANSPORT && the_client.code == NGTCP2_INVALID_TOKEN);
  CHECK(!the_server.c && stats(SERVER).conns == 0);
  return teardown();
}
static int case_retry_wrong_addr(uint64_t seed) { return token_refused(seed, 1, 0); }
static int case_retry_expired(uint64_t seed) { return token_refused(seed, 0, 5 * MQ_MS); }

/* Clients that never finish: only so many are held, and room comes back. */
static int case_half_open_cap(uint64_t seed) {
  CFG(cfg);
  cfg.max_half_open = 3;
  setup(seed, &cfg, NULL);
  net.cut = 1 << SERVER;
  mq_conn_t *c[10];
  for (int i = 0; i < 10; i++) { MUST((c[i] = dial())); flush_conn(CLIENT, c[i]); }
  RUN_UNTIL(0, 15);
  CHECK(stats(SERVER).half_open == 3 && stats(SERVER).conns == 3 && stats(SERVER).dropped >= 7);
  for (int i = 0; i < 10; i++) mq_conn_free(c[i], net.now);
  RUN_UNTIL(0, 30000);
  CHECK(stats(SERVER).half_open == 0);
  net.cut = 0;
  CHECK(open_pair() == 0);
  return teardown();
}
static int case_conn_cap(uint64_t seed) {
  CFG(cfg);
  cfg.max_conns = 2;
  setup(seed, &cfg, NULL);
  net.on_accept = accept_many;
  nextra = 0;
  mq_conn_t *c[5];
  for (int i = 0; i < 5; i++) { MUST((c[i] = dial())); flush_conn(CLIENT, c[i]); }
  RUN_UNTIL(0, 5000);
  CHECK(nextra == 2 && stats(SERVER).conns == 2);
  for (int i = 0; i < 5; i++) mq_conn_free(c[i], net.now);
  for (int i = 0; i < nextra; i++) mq_conn_free(extra[i].c, net.now);
  return teardown();
}

/* A large certificate, and a client that falls silent after its first flight. */
static int case_amplification(uint64_t seed) {
  static SSL_CTX *big;
  if (!big) big = qs_server_ctx(300, NULL);
  SSL_CTX *was = sctx;
  sctx = big;
  setup(seed, NULL, NULL);
  sctx = was;
  dial_main();
  settle();
  net.cut = 1 << CLIENT;
  RUN_UNTIL(0, 9000);
  size_t got = 0;
  got = 2 * 1200; /* the two packets that arrived */
  CHECK(net.bytes[SERVER] > 0 && net.bytes[SERVER] <= 3 * got + 3 * 104);
  net.cut = 0;
  return teardown();
}

static int case_version_negotiation(uint64_t seed) {
  setup(seed, NULL, NULL);
  uint8_t b[1200] = {0xc0, 0x1a, 0x2a, 0x3a, 0x4a, 8, 1, 2, 3, 4, 5, 6, 7, 8, 2, 9, 9};
  mq_path_t p = path_from(SERVER);
  put(b, 1199, SERVER, &p, net.now); /* too short to be worth an answer */
  RUN_UNTIL(0, 5);
  CHECK(net.sent[SERVER] == 0);
  put(b, 1200, SERVER, &p, net.now);
  RUN_UNTIL(0, 5);
  CHECK(net.sent[SERVER] == 1 && net.last_n[SERVER] < 100);
  const uint8_t *r = net.last[SERVER];
  CHECK((r[0] & 0x80) && r[1] == 0 && r[2] == 0 && r[3] == 0 && r[4] == 0);
  CHECK(r[5] == 2 && r[6] == 9 && r[8] == 8 && r[9] == 1); /* the IDs, swapped */
  CHECK(memcmp(r + 17, "\0\0\0\1", 4) == 0);
  net.nq = 0;
  return teardown();
}

/* The server process restarts and knows nothing of the connection. */
static int restart(uint64_t seed, int same_secret) {
  CFG(cfg);
  setup(seed, &cfg, NULL);
  CHECK(open_pair() == 0);
  RUN_UNTIL(0, 500);
  mq_endpoint_free(net.ep[SERVER]);
  the_server.c = NULL;
  if (!same_secret) cfg.secret[0] ^= 1;
  cfg.server_ctx = sctx;
  MUST((net.ep[SERVER] = mq_endpoint_new(&cfg)));
  uint64_t from = net.now;
  CHECK(client_stream(0, 5000) != NULL);
  RUN_UNTIL(the_client.closed, 120000);
  CHECK(stats(SERVER).stateless_resets > 0 && net.last_n[SERVER] <= 42);
  if (same_secret) CHECK(the_client.why == MQ_CLOSED_RESET && net.now - from < 1000 * MQ_MS);
  else CHECK(the_client.why == MQ_CLOSED_IDLE); /* a reset that is not ours means nothing */
  return teardown();
}
static int case_stateless_reset(uint64_t seed) { return restart(seed, 1); }
static int case_forged_reset(uint64_t seed) { return restart(seed, 0); }

static int case_reset_flood(uint64_t seed) {
  CFG(cfg);
  cfg.max_resets = 50;
  setup(seed, &cfg, NULL);
  echo_all = 0;
  CHECK(open_pair() == 0);
  int made = 0;
  for (int round = 0; round < 40 && !the_server.closed; round++) {
    int64_t id; size_t took; uint64_t code;
    for (int i = 0; i < 5 && mq_stream_open(the_client.c, 0, &id) == MQ_OK; i++, made++) {
      mq_stream_write(the_client.c, id, (const uint8_t *)"\0", 0, &took, &code);
      mq_stream_reset(the_client.c, id, 1);
      mq_stream_stop(the_client.c, id, 1);
    }
    RUN_UNTIL(the_server.closed, 50);
    for (int i = 0; i < the_server.ns; i++) mq_stream_reset(the_server.c, the_server.s[i].id, 0);
  }
  CHECK(the_server.closed && the_server.why == MQ_CLOSED_TRANSPORT && the_server.code == NGTCP2_INTERNAL_ERROR);
  CHECK(made >= 25 && made <= 60);
  return teardown();
}

static int case_migration(uint64_t seed) {
  setup(seed, NULL, NULL);
  CHECK(open_pair() == 0);
  for (int i = 0; i < ECHO_STREAMS; i++) CHECK(client_stream(0, ECHO_BYTES) != NULL);
  RUN_UNTIL(the_client.s[0].rx > 0, 60000);
  net.nat_port = 2000;
  RUN_UNTIL(echo_done() || the_client.closed, 60000);
  CHECK(echo_done() && !the_client.closed);
  mq_path_t p;
  mq_conn_path(the_server.c, &p);
  CHECK(port_of(&p.remote) == 2000);
  return teardown();
}
/* Two of four shards.  The client's packets come to the wrong one from its first
 * change of address on. */
static int passed_on;
static void pass_on(void *ud, unsigned owner, const mq_path_t *path, uint8_t ecn, const uint8_t *p, size_t n) {
  (void)ud;
  MUST(owner == 2 && !tick_held());
  passed_on++;
  if (!net.ep[SERVER]) return;
  passed_conn = mq_feed(net.ep[SERVER], path, ecn, p, n, net.now);
}
static void never_on(void *ud, unsigned owner, const mq_path_t *path, uint8_t ecn, const uint8_t *p, size_t n) {
  (void)ud; (void)owner; (void)path; (void)ecn; (void)p; (void)n;
  MUST(!"the owner passed its own packet on");
}
static int case_shards(uint64_t seed) {
  CFG(cfg);
  cfg.shards = 4; cfg.shard = 2;
  cfg.elsewhere = never_on;
  passed_on = 0;
  spare.on = 1; spare.n = 0;
  setup(seed, &cfg, NULL);
  mq_config_t other = cfg;
  other.shard = 1;
  other.elsewhere = pass_on;
  other.server_ctx = sctx;
  hooks(&other);
  MUST((net.beside = mq_endpoint_new(&other)));
  CHECK(open_pair() == 0);
  RUN_UNTIL(0, 500);
  spare.on = 0;
  /* A phone takes one of the spare IDs when it changes networks: they all lead
   * to the owner too. */
  CHECK(spare.n == 7);                     /* and the one in use: all that our client takes */
  uint8_t b[60] = {0x40};
  mq_path_t p = path_from(SERVER);
  for (int i = 0; i < spare.n; i++) {
    memcpy(b + 1, spare.id[i], 16);
    int was = passed_on;
    mq_feed(net.beside, &p, 0, b, sizeof b, net.now);
    CHECK(passed_on == was + 1);
  }
  passed_conn = NULL;
  for (int move = 0; move < 6; move++) {
    CHECK(client_stream(0, ECHO_BYTES) != NULL);
    RUN_UNTIL(the_client.s[move].rx > 0 || the_client.closed, 60000);
    net.nat_port = 2000 + move;
    RUN_UNTIL(the_client.s[move].fin_rx || the_client.closed, 60000);
    CHECK(the_client.s[move].fin_rx && the_client.s[move].rx == ECHO_BYTES && !the_client.closed);
  }
  mq_endpoint_stats_t st;
  mq_endpoint_stats(net.beside, &st);
  CHECK(passed_on > 6 + spare.n && st.elsewhere == (uint64_t)passed_on && st.conns == 0 && st.stateless_resets == 0);
  CHECK(stats(SERVER).elsewhere == 0);

  /* The owner starts anew: it is the one to say that it forgot. */
  mq_endpoint_free(net.ep[SERVER]);
  the_server.c = NULL;
  cfg.server_ctx = sctx;
  hooks(&cfg);
  MUST((net.ep[SERVER] = mq_endpoint_new(&cfg)));
  CHECK(client_stream(0, 100) != NULL);
  RUN_UNTIL(the_client.closed, 60000);
  CHECK(the_client.why == MQ_CLOSED_RESET && stats(SERVER).stateless_resets > 0);
  mq_endpoint_stats(net.beside, &st);
  CHECK(st.stateless_resets == 0);
  int rc = teardown();
  mq_endpoint_free(net.beside);
  net.beside = NULL;
  return rc;
}
/* IDs that are nobody's.  Some name a shard by chance, never one that is not there. */
static int guesses[256];
static void guessed(void *ud, unsigned owner, const mq_path_t *path, uint8_t ecn, const uint8_t *p, size_t n) {
  (void)ud; (void)path; (void)ecn; (void)p; (void)n;
  MUST(owner < 256);
  guesses[owner]++;
}
static int case_shard_guess(uint64_t seed) {
  CFG(cfg);
  cfg.shards = 4; cfg.shard = 1;
  cfg.elsewhere = guessed;
  memset(guesses, 0, sizeof guesses);
  setup(seed, &cfg, NULL);
  mq_path_t p = path_from(SERVER);
  uint8_t b[60];
  for (int i = 0; i < 20000; i++) {
    for (size_t k = 0; k < sizeof b; k++) b[k] = (uint8_t)rnd();
    b[0] = (uint8_t)(0x40 | (b[0] & 0x3f));
    CHECK(mq_feed(net.ep[SERVER], &p, 0, b, sizeof b, net.now) == NULL);
    settle();
    net.nq = 0;
  }
  int all = 0;
  for (int i = 0; i < 256; i++) all += guesses[i];
  CHECK(guesses[0] && guesses[2] && guesses[3] && all == guesses[0] + guesses[2] + guesses[3]);
  CHECK(all < 600);
  return teardown();
}
/* What the IDs of one shard show to others: nothing in common. */
static int case_shard_hidden(uint64_t seed) {
  CFG(cfg);
  cfg.shards = 4; cfg.shard = 3;
  cfg.elsewhere = never_on;
  setup(seed, &cfg, NULL);
  int seen = 0;
  for (int i = 0; i < 12; i++) {
    CHECK(open_pair() == 0);
    RUN_UNTIL(0, 200);
    seen += net.first_bytes;
    net.first_bytes = 0;
    mq_conn_free(the_client.c, net.now);
    RUN_UNTIL(the_server.closed, 60000);
    mq_conn_free(the_server.c, net.now);
    memset(&the_client, 0, sizeof the_client);
    memset(&the_server, 0, sizeof the_server);
  }
  CHECK(seen >= 9);
  return teardown();
}
static int case_path_flood(uint64_t seed) {
  setup(seed, NULL, NULL);
  CHECK(open_pair() == 0);
  RUN_UNTIL(0, 500);
  int moves = 0;
  for (; moves < 60 && !the_server.closed; moves++) {
    net.nat_port = 2000 + moves;
    CHECK(client_stream(1, 10) != NULL || moves > 0);
    RUN_UNTIL(the_server.closed, 200);
  }
  CHECK(the_server.closed && the_server.why == MQ_CLOSED_TRANSPORT && moves >= 8 && moves <= 20);
  return teardown();
}

/* The endpoint's own buffer cap, shared by every connection. */
static int case_buffer_cap(uint64_t seed) {
  CFG(cfg);
  cfg.max_buffered = 100000;
  setup(seed, NULL, &cfg);
  CHECK(open_pair() == 0);
  for (int i = 0; i < 8; i++) CHECK(client_stream(1, 100000) != NULL);
  CHECK(stats(CLIENT).buffered >= 90000 && stats(CLIENT).buffered <= 100000 + 8 * 16384);
  int all = 0;
  RUN_UNTIL(({ all = the_server.ns == 8;
               for (int i = 0; i < the_server.ns; i++) all &= the_server.s[i].fin_rx; all; }), 60000);
  CHECK(all);
  return teardown();
}

/* Hostile frames, one full packet at a time. */
static uint64_t forged; /* frames so far */
static int forge_packets(int n) {
  int64_t id;
  strm *s = the_client.ns ? &the_client.s[0] : NULL;
  if (!s) { CHECK(mq_stream_open(the_client.c, 1, &id) == MQ_OK); s = find(&the_client, id); }
  s->want_tx = UINT64_MAX;
  for (long until = net.sent[CLIENT] + n; net.sent[CLIENT] < until && !the_server.closed && !the_client.closed;) {
    push(&the_client, s);
    if (!step(net.now + 1000 * MQ_MS)) break;
  }
  return 0;
}
/* One byte at every other offset, over four streams. */
static void forge_fragments(uint8_t *f, size_t n) {
  while (n >= 20) {
    uint64_t at = 1 + forged / 4 % 131071 * 2, k = 0;
    f[k++] = 0x0e; /* STREAM, with offset and length */
    k += varint(f + k, 4 * (forged % 4));
    k += varint(f + k, at);
    f[k++] = 1; f[k++] = 'x';
    forged++; f += k; n -= k;
  }
}
static int case_fragments(uint64_t seed) {
  setup(seed, NULL, NULL);
  echo_all = 0;
  CHECK(open_pair() == 0);
  forged = 0; forge = forge_fragments;
  forge_packets(9000);
  forge = NULL;
  settle();
  CHECK(the_server.closed && the_server.why == MQ_CLOSED_TRANSPORT);
  CHECK(forged < 50000);
  return teardown();
}
/* New IDs for the server to use, each retiring the last. */
static void forge_new_ids(uint8_t *f, size_t n) {
  while (n >= 50) {
    size_t k = 0;
    uint64_t seq = ++forged;
    f[k++] = 0x18;
    k += varint(f + k, seq);
    k += varint(f + k, seq);
    f[k++] = 8;
    for (int i = 0; i < 8; i++) f[k++] = (uint8_t)(seq >> (8 * i));
    for (int i = 0; i < 16; i++) f[k++] = (uint8_t)(seq * 7 + (uint64_t)i);
    f += k; n -= k;
  }
}
static int case_cid_churn(uint64_t seed) {
  setup(seed, NULL, NULL);
  CHECK(open_pair() == 0);
  RUN_UNTIL(0, 500);
  forged = 0; forge = forge_new_ids;
  forge_packets(2000);
  forge = NULL;
  settle();
  CHECK(the_server.closed && the_server.why == MQ_CLOSED_TRANSPORT);
  CHECK(forged < 20000 && stats(SERVER).ids <= 32);
  return teardown();
}
/* Retiring ours makes the server issue more: never more than a few at a time. */
static void forge_retire(uint8_t *f, size_t n) {
  size_t k = 0;
  (void)n;
  uint64_t newest = stats(SERVER).ids_issued; /* ID 0 came with the handshake */
  f[k++] = newest > forged ? 0x19 : 0x01; /* each once, else PING */
  if (newest > forged) varint(f + k, forged = newest);
}
static int case_cid_retire(uint64_t seed) {
  CFG(cfg);
  cfg.stream_window = cfg.conn_window = 64 << 20; /* what forge replaces never arrives, and uses it up */
  setup(seed, &cfg, NULL);
  CHECK(open_pair() == 0);
  RUN_UNTIL(0, 500);
  uint64_t issued = stats(SERVER).ids_issued;
  forged = 0; forge = forge_retire; hide_new_ids = 1;
  size_t most = 0;
  for (int i = 0; i < 200 && !the_server.closed && stats(SERVER).ids_issued < 40; i++) {
    forge_packets(1);
    RUN_UNTIL(0, 100);
    if (stats(SERVER).ids > most) most = stats(SERVER).ids;
  }
  forge = NULL;
  hide_new_ids = 0;
  CHECK(!the_server.closed && !the_client.closed && most <= 32 && stats(SERVER).ids_issued >= issued + 20); /* they were retired, and replaced */
  return teardown();
}

/* ── Cases: calls and packets in awkward orders ───────────────────────── */

/* The host stops a stream when it hears of it, with its data still to report. */
static int case_stop_on_open(uint64_t seed) {
  setup(seed, NULL, NULL);
  echo_all = 0;
  CHECK(open_pair() == 0);
  CHECK(client_stream(0, 5) != NULL);
  settle();
  net.sv = NULL; /* its events stay uncollected */
  RUN_UNTIL(0, 15);
  mq_event_t ev;
  int opened = 0;
  while (mq_conn_event(the_server.c, &ev)) {
    CHECK(ev.kind == MQ_EV_OPENED);
    opened++;
    CHECK(mq_stream_stop(the_server.c, ev.stream, 1) == MQ_OK);
  }
  CHECK(opened == 1);
  net.sv = &the_server;
  return teardown();
}
/* The peer stops a stream whose WRITABLE is waiting and which is finished. */
static int case_stop_after_finish(uint64_t seed) {
  CFG(cfg);
  cfg.max_send_buffer = 1000;
  setup(seed, NULL, &cfg);
  echo_all = 0;
  CHECK(open_pair() == 0);
  RUN_UNTIL(0, 200);
  static const uint8_t z[5000];
  int64_t id; size_t took; uint64_t code; mq_event_t ev;
  CHECK(mq_stream_open(the_client.c, 0, &id) == MQ_OK);
  CHECK(mq_stream_write(the_client.c, id, z, sizeof z, &took, &code) == MQ_OK && took == 1000);
  settle();
  net.cl = NULL;
  the_server.no_read = 1;
  RUN_UNTIL(0, 100);
  CHECK(mq_stream_finish(the_client.c, id) == MQ_OK);
  CHECK(mq_stream_stop(the_server.c, id, 3) == MQ_OK);
  RUN_UNTIL(0, 40);
  while (mq_conn_event(the_client.c, &ev)) CHECK(ev.kind != MQ_EV_WRITABLE && ev.kind != MQ_EV_NONE);
  net.cl = &the_client;
  return teardown();
}
/* With threads, the driver may read the clock and then wait for the lock while
 * a writer goes on to a later time. */
static int case_clock_behind(uint64_t seed) {
  setup(seed, NULL, NULL);
  CHECK(open_pair() == 0);
  uint8_t b[MQ_MAX_DATAGRAM], ecn; mq_path_t p;
  for (int i = 0; i < 4; i++) {
    CHECK(client_stream(0, 3000) != NULL);
    for (int side = 0; side < 2; side++)
      while (mq_conn_send(side ? the_server.c : the_client.c, &p, &ecn, b, net.now + 40 * MQ_MS)) {}
    for (int k = 0; k < 6; k++) step(net.now + 1000 * MQ_MS);
  }
  while (mq_conn_send(the_client.c, &p, &ecn, b, net.now + 400 * MQ_MS)) {}
  mq_conn_close(the_client.c, 1, "", 0, net.now);
  while (mq_conn_send(the_server.c, &p, &ecn, b, net.now + 400 * MQ_MS)) {}
  mq_conn_free(the_server.c, net.now);
  the_server.c = NULL;
  return teardown();
}
/* The connection's window is used up; a FIN on another stream needs none. */
static int case_fin_past_blocked(uint64_t seed) {
  setup(seed, NULL, NULL);
  echo_all = 0;
  CHECK(open_pair() == 0);
  the_server.no_read = 1;
  RUN_UNTIL(0, 200);
  int64_t id; size_t took, got; uint64_t code; uint8_t b[8];
  CHECK(mq_stream_open(the_client.c, 1, &id) == MQ_OK);
  CHECK(mq_stream_write(the_client.c, id, (const uint8_t *)"hi", 2, &took, &code) == MQ_OK);
  RUN_UNTIL(0, 100);
  for (int i = 0; i < 6; i++) CHECK(client_stream(1, 300000) != NULL);
  RUN_UNTIL(0, 3000);
  CHECK(mq_stream_finish(the_client.c, id) == MQ_OK);
  RUN_UNTIL(0, 1000);
  CHECK(mq_stream_read(the_server.c, id, b, sizeof b, &got, &code) == MQ_OK && got == 2);
  CHECK(mq_stream_read(the_server.c, id, b, sizeof b, &got, &code) == MQ_FIN);
  return teardown();
}
/* A connection that ends before the host has accepted it, by the host's own
 * hand while flushing: nothing is left behind. */
static int case_closed_unaccepted(uint64_t seed) {
  setup(seed, NULL, NULL);
  dial_main();
  RUN_UNTIL(net.fed[SERVER] != NULL, 1000);
  CHECK(net.fed[SERVER] && stats(SERVER).half_open == 1);
  mq_conn_close(net.fed[SERVER], 1, "", 0, net.now);
  flush_conn(SERVER, net.fed[SERVER]);
  RUN_UNTIL(the_client.closed, 5000);
  CHECK(the_client.closed);
  RUN_UNTIL(0, 1000);
  CHECK(stats(SERVER).conns == 0 && stats(SERVER).half_open == 0);
  return teardown();
}

/* A client that breaks a rule right after its handshake, before the host has
 * accepted it: its next packet is answered by the close again, not by a
 * stateless reset, which says the server has forgotten it (RFC 9000, 10.2). */
static void forge_done(uint8_t *f, size_t n) { (void)n; f[0] = 0x1e; } /* HANDSHAKE_DONE, a server's to send */
static int case_broken_unaccepted(uint64_t seed) {
  setup(seed, NULL, NULL);
  net.hold_accept = 1;
  dial_main();
  RUN_UNTIL(the_client.connected && stats(SERVER).half_open == 0, 5000);
  CHECK(the_client.connected && stats(SERVER).conns == 1);
  forge = forge_done;
  forge_packets(1);
  forge = NULL;
  RUN_UNTIL(the_client.closed, 1000);
  CHECK(the_client.why == MQ_CLOSED_TRANSPORT && the_client.code == NGTCP2_PROTOCOL_VIOLATION);
  CHECK(!mq_accept(net.ep[SERVER]));
  long before = net.sent[SERVER];
  for (int i = 0; i < 64 && net.sent[SERVER] == before; i++) { /* said again ever more rarely */
    mq_path_t p = path_from(SERVER);
    put(net.last[CLIENT], net.last_n[CLIENT], SERVER, &p, net.now);
    step(net.now);
  }
  CHECK(net.sent[SERVER] > before && stats(SERVER).stateless_resets == 0 && stats(SERVER).conns == 1);
  RUN_UNTIL(0, 5000);
  CHECK(stats(SERVER).conns == 0);
  return teardown();
}

/* Forged first packets: their keys come from the packet itself, so anyone can
 * seal one, from any address. */
static int junk_kind;
static void forge_junk(uint8_t *f, size_t n) {
  (void)n;
  if (junk_kind == 0) { f[0] = 6; f[1] = 0; f[2] = 0x40; f[3] = 100; memset(f + 4, 0xff, 100); } /* not TLS */
  if (junk_kind == 1) { f[0] = 6; f[1] = 0x44; f[2] = 0; f[3] = 0x40; f[4] = 100; memset(f + 5, 1, 100); } /* a later part */
  if (junk_kind == 2) f[0] = 0x1c; /* CONNECTION_CLOSE */
}
static int case_forged_initials(uint64_t seed) {
  enum { N = 1000 };
  static uint8_t pk[N][1500];
  static size_t len[N];
  uint8_t b[MQ_MAX_DATAGRAM], ecn;
  mq_path_t p;
  setup(seed, NULL, NULL);
  net.cl = net.sv = NULL;
  junk_kind = (int)(seed % 4); /* 3: the seal itself is wrong */
  if (junk_kind < 3) { forge = forge_junk; forge_long = 1; }
  for (int i = 0; i < N; i++) {
    mq_conn_t *c = dial();
    len[i] = mq_conn_send(c, &p, &ecn, pk[i], net.now);
    if (junk_kind == 3) pk[i][len[i] - 1] ^= 1;
    mq_conn_free(c, net.now);
    while (mq_endpoint_send(net.ep[CLIENT], &p, b)) {}
  }
  forge = NULL; forge_long = 0;
  uint32_t most = 0;
  for (int i = 0; i < N; i++) { /* 10,000 a second */
    mq_path_t q = path_from(SERVER);
    set_addr(&q.remote, &q.remote_len, 2000 + i);
    net.now += MQ_MS / 10;
    while (mq_tick(net.ep[SERVER], net.now)) {}
    mq_feed(net.ep[SERVER], &q, 0, pk[i], len[i], net.now);
    while (mq_endpoint_send(net.ep[SERVER], &p, b)) {}
    if (stats(SERVER).conns > most) most = stats(SERVER).conns;
  }
  CHECK(most <= 101 && stats(SERVER).retries >= N - 150);
  net.cl = &the_client; net.sv = &the_server;
  dial_main();
  RUN_UNTIL(the_client.connected, 500); /* an honest client still gets in */
  CHECK(the_client.connected);
  return teardown();
}
static int case_early_cap(uint64_t seed) {
  CFG(cfg);
  cfg.max_early = 3;
  setup(seed, &cfg, NULL);
  mq_conn_t *c[10];
  for (int i = 0; i < 10; i++) { /* only the second half of each ClientHello */
    uint8_t b[MQ_MAX_DATAGRAM], ecn; mq_path_t p; size_t n;
    MUST((c[i] = dial()));
    CHECK(mq_conn_send(c[i], &p, &ecn, b, net.now) > 0);
    CHECK((n = mq_conn_send(c[i], &p, &ecn, b, net.now)) > 0);
    transmit(CLIENT, &p, b, n);
  }
  RUN_UNTIL(0, 12);
  CHECK(stats(SERVER).early == 3 && stats(SERVER).conns == 0);
  for (int i = 0; i < 10; i++) mq_conn_free(c[i], net.now);
  RUN_UNTIL(0, 200);
  CHECK(stats(SERVER).early == 0);
  return teardown();
}
/* What each window and stream limit lets an honest peer do, exactly. */
static int case_windows(uint64_t seed) {
  CFG(cfg);
  cfg.max_streams_bidi = 5; cfg.max_streams_uni = 7;
  cfg.stream_window = 50000;
  setup(seed, &cfg, NULL);
  echo_all = 0;
  CHECK(open_pair() == 0);
  the_server.no_read = 1;
  int64_t id; int n = 0;
  while (mq_stream_open(the_client.c, 1, &id) == MQ_OK) n++;
  CHECK(n == 7);
  for (n = 0; mq_stream_open(the_client.c, 0, &id) == MQ_OK; n++) {}
  CHECK(n == 5);
  strm *u = find(&the_client, 2), *b = find(&the_client, 0);
  u->want_tx = b->want_tx = 200000;
  push(&the_client, u);
  RUN_UNTIL(0, 2000);
  CHECK(net.peak >= 50000 && net.peak <= 60000);
  push(&the_client, b);
  RUN_UNTIL(0, 2000);
  CHECK(net.peak >= 100000 && net.peak <= 120000);
  return teardown();
}
/* A peer that ignores them. */
static int broke;
static void forge_over(uint8_t *f, size_t n) {
  size_t k = 0;
  (void)n;
  f[k++] = 0x0e;
  k += varint(f + k, broke == 0 ? 4 * 100 : broke == 1 ? 4 * 100 + 2 : 2);
  k += varint(f + k, broke == 2 ? 256 << 10 : 0);
  f[k++] = 1; f[k++] = 'x';
}
static int case_limits_broken(uint64_t seed) {
  broke = (int)(seed % 3); /* a stream too many, of each kind; a byte past the window */
  setup(seed, NULL, NULL);
  echo_all = 0;
  CHECK(open_pair() == 0);
  RUN_UNTIL(0, 200);
  forge = forge_over;
  forge_packets(1);
  forge = NULL;
  RUN_UNTIL(the_server.closed, 100);
  CHECK(the_server.closed && the_server.why == MQ_CLOSED_TRANSPORT);
  CHECK(the_server.code == (broke == 2 ? NGTCP2_FLOW_CONTROL_ERROR : NGTCP2_STREAM_LIMIT_ERROR));
  return teardown();
}

#ifndef QUIC_ENGINE_NO_MAIN
/* ── Main ─────────────────────────────────────────────────────────────── */

static const struct { const char *name; int (*run)(uint64_t); int seeds; } cases[] = {
  {"handshake", case_handshake, 5},
  {"echo", case_echo, 3},
  {"echo_loss", case_echo_loss, 50},
  {"uni", case_uni, 3},
  {"many_streams", case_many_streams, 3},
  {"reset", case_reset, 3},
  {"stop", case_stop, 3},
  {"close_code", case_close_code, 3},
  {"close_lost", case_close_lost, 3},
  {"read_after_close", case_read_after_close, 3},
  {"close_at_once", case_close_at_once, 3},
  {"refuse", case_refuse, 3},
  {"idle", case_idle, 2},
  {"handshake_timeout", case_handshake_timeout, 2},
  {"bad_alpn", case_bad_alpn, 2},
  {"backpressure", case_backpressure, 3},
  {"send_growth", case_send_growth, 3},
  {"slow_reader", case_slow_reader, 2},
  {"partial_reader", case_partial_reader, 2},
  {"early_half", case_early_half, 5},
  {"freed_early", case_freed_early, 200},
  {"retry", case_retry, 3},
  {"retry_wrong_addr", case_retry_wrong_addr, 2},
  {"retry_expired", case_retry_expired, 2},
  {"half_open_cap", case_half_open_cap, 2},
  {"conn_cap", case_conn_cap, 2},
  {"amplification", case_amplification, 2},
  {"version_negotiation", case_version_negotiation, 2},
  {"stateless_reset", case_stateless_reset, 2},
  {"forged_reset", case_forged_reset, 2},
  {"reset_flood", case_reset_flood, 2},
  {"migration", case_migration, 3},
  {"shards", case_shards, 3},
  {"shard_guess", case_shard_guess, 1},
  {"shard_hidden", case_shard_hidden, 1},
  {"path_flood", case_path_flood, 2},
  {"buffer_cap", case_buffer_cap, 2},
  {"fragments", case_fragments, 1},
  {"cid_churn", case_cid_churn, 1},
  {"cid_retire", case_cid_retire, 1},
  {"stop_on_open", case_stop_on_open, 1},
  {"stop_after_finish", case_stop_after_finish, 1},
  {"clock_behind", case_clock_behind, 2},
  {"fin_past_blocked", case_fin_past_blocked, 1},
  {"closed_unaccepted", case_closed_unaccepted, 1},
  {"broken_unaccepted", case_broken_unaccepted, 2},
  {"forged_initials", case_forged_initials, 4},
  {"early_cap", case_early_cap, 1},
  {"windows", case_windows, 1},
  {"limits_broken", case_limits_broken, 3},
};

int main(int argc, char **argv) {
  const char *only = NULL;
  long seeds = 0, one = -1, first = 0;
  for (int i = 1; i < argc; i += 2) {
    if (i + 1 < argc && !strcmp(argv[i], "--only")) only = argv[i + 1];
    else if (i + 1 < argc && !strcmp(argv[i], "--seeds")) seeds = atol(argv[i + 1]);
    else if (i + 1 < argc && !strcmp(argv[i], "--first")) first = atol(argv[i + 1]);
    else if (i + 1 < argc && !strcmp(argv[i], "--seed")) one = atol(argv[i + 1]);
    else { fprintf(stderr, "usage: %s [--only CASE] [--seeds N] [--first SEED] [--seed N]\n", argv[0]); return 2; }
  }
  sctx = qs_server_ctx(0, NULL);
  cctx = qs_client_ctx(0);
  int failed = 0, ran = 0;
  for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
    if (only && strcmp(only, cases[i].name)) continue;
    ran++;
    long from = one >= 0 ? one : first, n = one >= 0 ? 1 : seeds ? seeds : cases[i].seeds, s;
    for (s = from; s < from + n; s++) if (cases[i].run((uint64_t)s) != 0) break;
    if (s < from + n) { printf("FAIL %s (seed %ld)\n", cases[i].name, s); failed = 1; }
    else printf("ok %s\n", cases[i].name);
    fflush(stdout);
  }
  SSL_CTX_free(sctx);
  SSL_CTX_free(cctx);
  if (!ran) { fprintf(stderr, "no such case\n"); return 2; }
  return failed;
}
#endif
