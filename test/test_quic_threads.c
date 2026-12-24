/* test/test_quic_threads.c — march_quic_engine.h's locking contract, with real
 * threads: for each endpoint one driver, and a worker for each connection that
 * reads, writes and sends under that connection's lock alone.  Real clock,
 * in-memory network.  scripts/quic-tls-test.sh --threads; with --tsan under
 * ThreadSanitizer. */
#define QUIC_ENGINE_NO_MAIN
#include "test_quic_engine.c"
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>

#define CONNS 6
#define ROUNDS 40      /* streams a client opens, one after another */
#define ROUND_BYTES 20000

typedef struct {
  pthread_mutex_t m;
  mq_conn_t *c;
  int side, port;
  int64_t id;          /* client: the stream of this round */
  size_t tx, rx;
  atomic_int done;
} peer;
static peer peers[2][CONNS];
static atomic_int stop, nserver;

typedef struct { uint8_t d[1500]; size_t n; mq_path_t path; } pkt;
static struct { pthread_mutex_t m; pkt q[4096]; unsigned head, tail; } wire[2]; /* to each side */
static pthread_mutex_t ep_mutex[2] = {PTHREAD_MUTEX_INITIALIZER, PTHREAD_MUTEX_INITIALIZER};

static void ep_lock(void *u) { pthread_mutex_lock(u); }
static void ep_unlock(void *u) { pthread_mutex_unlock(u); }
static void c_lock(void *u, mq_conn_t *c) { (void)u; peer *p = mq_conn_user(c); if (p) pthread_mutex_lock(&p->m); }
static void c_unlock(void *u, mq_conn_t *c) { (void)u; peer *p = mq_conn_user(c); if (p) pthread_mutex_unlock(&p->m); }

static uint64_t clock_now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}
static void deliver(int from, const mq_path_t *path, const uint8_t *b, size_t n) {
  int to = !from;
  pthread_mutex_lock(&wire[to].m);
  if (wire[to].tail - wire[to].head < 4096) {
    pkt *k = &wire[to].q[wire[to].tail++ & 4095];
    memcpy(k->d, b, n);
    k->n = n;
    k->path = (mq_path_t){path->remote, path->local, path->remote_len, path->local_len};
  }
  pthread_mutex_unlock(&wire[to].m);
}
static void flush(int side, mq_conn_t *c) {
  uint8_t b[MQ_MAX_DATAGRAM], ecn;
  mq_path_t p;
  size_t n;
  while ((n = mq_conn_send(c, &p, &ecn, b, clock_now()))) deliver(side, &p, b, n);
}

/* Under p->m. */
static void work_once(peer *p) {
  mq_event_t ev;
  uint8_t b[4096];
  size_t got, took;
  uint64_t code;
  while (mq_conn_event(p->c, &ev)) {
    MUST(ev.kind != MQ_EV_CLOSED);
    if (p->side == SERVER && ev.kind == MQ_EV_OPENED) { p->id = ev.stream; p->tx = p->rx = 0; }
    if (p->side == SERVER && ev.kind != MQ_EV_READABLE && ev.kind != MQ_EV_WRITABLE) continue;
    if (ev.kind != MQ_EV_READABLE) continue;
    mq_rc rc;
    while ((rc = mq_stream_read(p->c, ev.stream, b, sizeof b, &got, &code)) == MQ_OK) {
      for (size_t i = 0; i < got; i++) MUST(b[i] == pat(ev.stream, p->rx + i));
      p->rx += got;
      if (p->side == SERVER) { MUST(mq_stream_write(p->c, ev.stream, b, got, &took, &code) == MQ_OK && took == got); }
    }
    if (rc == MQ_FIN && p->side == SERVER) mq_stream_finish(p->c, ev.stream);
    if (rc == MQ_FIN && p->side == CLIENT) { MUST(p->rx == ROUND_BYTES); p->id = -1; p->done++; }
  }
  if (p->side == CLIENT && p->id < 0 && p->done < ROUNDS && mq_conn_established(p->c) &&
      mq_stream_open(p->c, 0, &p->id) == MQ_OK) {
    static _Thread_local uint8_t data[ROUND_BYTES];
    for (size_t i = 0; i < sizeof data; i++) data[i] = pat(p->id, i);
    p->rx = 0;
    MUST(mq_stream_write(p->c, p->id, data, sizeof data, &took, &code) == MQ_OK && took == sizeof data);
    mq_stream_finish(p->c, p->id);
  }
  flush(p->side, p->c);
}
static void *worker(void *a) {
  peer *p = a;
  while (!stop) {
    pthread_mutex_lock(&p->m);
    if (p->c) work_once(p);
    pthread_mutex_unlock(&p->m);
    usleep(100);
  }
  return NULL;
}
static void *driver(void *a) {
  int side = (int)(intptr_t)a;
  mq_endpoint_t *ep = net.ep[side];
  uint8_t b[MQ_MAX_DATAGRAM];
  mq_path_t path;
  mq_conn_t *c;
  size_t n;
  while (!stop) {
    static _Thread_local pkt k;
    int got = 0;
    pthread_mutex_lock(&wire[side].m);
    if (wire[side].head != wire[side].tail) { k = wire[side].q[wire[side].head++ & 4095]; got = 1; }
    pthread_mutex_unlock(&wire[side].m);
    for (int due = 0; (c = !due && got ? mq_feed(ep, &k.path, 0, k.d, k.n, clock_now()) : mq_tick(ep, clock_now())) || !due; due = 1) {
      if (!c) continue;
      peer *p = mq_conn_user(c);
      if (p) pthread_mutex_lock(&p->m);
      flush(side, c);
      if (p) pthread_mutex_unlock(&p->m);
    }
    while (side == SERVER && (c = mq_accept(ep))) {
      peer *p = &peers[SERVER][nserver++];
      MUST(nserver <= CONNS);
      pthread_mutex_lock(&p->m);
      p->c = c;
      mq_conn_set_user(c, p);
      pthread_mutex_unlock(&p->m);
    }
    while ((n = mq_endpoint_send(ep, &path, b))) deliver(side, &path, b, n);
    (void)mq_endpoint_deadline(ep);
    if (!got) usleep(50);
  }
  return NULL;
}

int main(void) {
  sctx = qs_server_ctx(0, NULL);
  cctx = qs_client_ctx(0);
  for (int side = 0; side < 2; side++) {
    CFG(cfg);
    cfg.lock = ep_lock; cfg.unlock = ep_unlock; cfg.conn_lock = c_lock; cfg.conn_unlock = c_unlock;
    cfg.ud = &ep_mutex[side];
    cfg.server_ctx = side == SERVER ? sctx : NULL;
    MUST((net.ep[side] = mq_endpoint_new(&cfg)));
    pthread_mutex_init(&wire[side].m, NULL);
  }
  for (int i = 0; i < CONNS; i++) {
    for (int side = 0; side < 2; side++) {
      pthread_mutex_init(&peers[side][i].m, NULL);
      peers[side][i].side = side;
      peers[side][i].id = -1;
    }
    peer *p = &peers[CLIENT][i];
    SSL *ssl = SSL_new(cctx);
    mq_path_t path = path_from(CLIENT);
    set_addr(&path.local, &path.local_len, 3000 + i);
    MUST(SSL_set_alpn_protos(ssl, (const unsigned char *)"\x05march", 6) == 0);
    MUST((p->c = mq_connect(net.ep[CLIENT], ssl, &path, clock_now())));
    mq_conn_set_user(p->c, p);
  }
  pthread_t t[2 * CONNS + 2];
  int nt = 0;
  for (int side = 0; side < 2; side++) {
    MUST(pthread_create(&t[nt++], NULL, driver, (void *)(intptr_t)side) == 0);
    for (int i = 0; i < CONNS; i++) MUST(pthread_create(&t[nt++], NULL, worker, &peers[side][i]) == 0);
  }
  uint64_t end = clock_now() + 60000 * MQ_MS;
  int all = 0;
  while (!all && clock_now() < end) {
    usleep(1000);
    all = 1;
    for (int i = 0; i < CONNS; i++) all &= peers[CLIENT][i].done == ROUNDS;
  }
  stop = 1;
  for (int i = 0; i < nt; i++) pthread_join(t[i], NULL);
  for (int side = 0; side < 2; side++) mq_endpoint_free(net.ep[side]);
  SSL_CTX_free(sctx);
  SSL_CTX_free(cctx);
  printf("%s threads (%d connections, %d streams each)\n", all ? "ok" : "FAIL", CONNS, ROUNDS);
  return !all;
}
