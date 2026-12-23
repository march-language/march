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
  int side, connected, closed, opened, writable, stopped, no_read;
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
  size_t peak;          /* most bytes the server endpoint ever buffered */
  int swap_first;       /* deliver the client's second datagram before its first */
  app *cl, *sv;         /* the connections under test */
  app *(*on_accept)(mq_conn_t *c);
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
  if (a->no_read) return;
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
  while ((n = mq_conn_send(c, &p, &ecn, b, net.now)) > 0) transmit(side, &p, b, n);
}

/* Everything both hosts do between two moments. */
static void settle(void) {
  uint8_t b[MQ_MAX_DATAGRAM];
  mq_path_t p;
  size_t n;
  mq_conn_t *c;
  if (net.ep[SERVER])
    while ((c = mq_accept(net.ep[SERVER])))
      MUST(net.on_accept(c));
  app *as[2] = {net.cl, net.sv};
  for (int i = 0; i < 2; i++) if (as[i] && as[i]->c) { collect(as[i]); flush_conn(i, as[i]->c); }
  for (int i = 0; i < 2; i++)
    if (net.ep[i]) while ((n = mq_endpoint_send(net.ep[i], &p, b)) > 0) transmit(i, &p, b, n);
  if (net.ep[SERVER]) {
    mq_endpoint_stats_t st;
    mq_endpoint_stats(net.ep[SERVER], &st);
    if (st.buffered > net.peak) net.peak = st.buffered;
  }
}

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
    while ((c = mq_tick(net.ep[who], net.now))) { MUST(guard++ < 100000); flush_conn(who, c); }
    return 1;
  }
  packet k = net.q[best];
  net.q[best] = net.q[--net.nq];
  if (net.ep[k.to]) {
    uint8_t *exact = malloc(k.n ? k.n : 1); /* so ASAN sees an overread */
    memcpy(exact, k.data, k.n);
    c = mq_feed(net.ep[k.to], &k.path, 0, exact, k.n, net.now);
    free(exact);
    if (c) flush_conn(k.to, c);
  }
  return 1;
}

#define RUN_UNTIL(cond, ms) do { \
  uint64_t end_ = net.now + (uint64_t)(ms) * MQ_MS; \
  while (settle(), !(cond) && step(end_)) {} } while (0)

static app the_client, the_server;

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
  net.ep[CLIENT] = mq_endpoint_new(client ? client : &d);
  mq_config_t s = server ? *server : d;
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

/* Free both connections, let late packets drain, and check nothing is held. */
static int teardown(void) {
  app *as[2] = {&the_client, &the_server};
  for (int i = 0; i < 2; i++) if (as[i]->c) { mq_conn_free(as[i]->c, net.now); as[i]->c = NULL; }
  net.sv = &(app){0};
  net.cl = NULL;
  net.on_accept = accept_one;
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

/* The second packet of a post-quantum ClientHello first (design, rule 5). */
static int case_early_half(uint64_t seed) {
  setup(seed, NULL, NULL);
  net.swap_first = 1;
  uint64_t from = net.now;
  CHECK(open_pair() == 0);
  CHECK(net.now - from < 200 * MQ_MS); /* no probe timeout, which is near 1 s */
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
  {"idle", case_idle, 2},
  {"handshake_timeout", case_handshake_timeout, 2},
  {"bad_alpn", case_bad_alpn, 2},
  {"backpressure", case_backpressure, 3},
  {"slow_reader", case_slow_reader, 2},
  {"early_half", case_early_half, 5},
  {"freed_early", case_freed_early, 200},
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
