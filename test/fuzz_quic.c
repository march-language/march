/* test/fuzz_quic.c — fuzz the QUIC engine (runtime/march_quic_engine.c) and
 * the ngtcp2 under it.  scripts/fuzz-quic.sh builds it with libFuzzer, ASAN
 * and UBSan (the nightly fuzz-quic job); with -DFUZZ_QUIC_STANDALONE it has
 * its own main, which runs the files named on the command line, or a fixed
 * number of seeded random inputs (runtest).
 *
 * Random bytes on the wire stop at the packet's seal, so the input is a
 * script for the network of test_quic_engine.c instead: frames of the
 * fuzzer's choosing sealed with the real keys, raw datagrams, time, address
 * changes and calls by the host.  Besides memory errors and ngtcp2's own
 * assertions it checks that both endpoints stay within their limits and hold
 * nothing once their connections are gone. */
#define QUIC_ENGINE_NO_MAIN
#include "test_quic_engine.c"

static const uint8_t *in;
static size_t left;
static unsigned take(void) { if (!left) return 0; left--; return *in++; }

static void forge_input(uint8_t *f, size_t n) {
  size_t k = take() * 5;
  if (k > left) k = left;
  if (k > n) k = n;
  if (k) memcpy(f, in, k);
  in += k; left -= k;
}

/* A host that reads and answers without caring what the bytes are. */
static int64_t seen[8];
static void host_call(app *a);
static void fuzz_collect(app *a) {
  mq_event_t ev;
  uint8_t b[512];
  size_t got;
  uint64_t code;
  while (mq_conn_event(a->c, &ev)) {
    MUST(!a->closed);
    if (ev.kind == MQ_EV_CLOSED) { a->closed = 1; MUST(mq_conn_closed(a->c, NULL, NULL) != MQ_OPEN); }
    if (ev.kind == MQ_EV_CONNECTED) a->connected++;
    if (ev.stream >= 0) seen[(ev.stream >> 2) & 7] = ev.stream;
    if (ev.kind == MQ_EV_READABLE && !a->no_read)
      while (mq_stream_read(a->c, ev.stream, b, sizeof b, &got, &code) == MQ_OK) MUST(got > 0 && got <= sizeof b);
    if (left && take() < 64) host_call(a); /* between two events */
  }
}

static void host_call(app *a) {
  static uint8_t data[4096];
  unsigned op = take();
  int64_t id = seen[take() & 7];
  size_t got; uint64_t code;
  uint8_t b[256];
  if (!a->c) return;
  switch (op % 9) {
  case 0: case 1: if (mq_stream_open(a->c, op % 9, &id) == MQ_OK) { seen[(id >> 2) & 7] = id; mq_stream_write(a->c, id, data, 100, &got, &code); } break;
  case 2: { size_t n = take() * 16; MUST(mq_stream_write(a->c, id, data, n, &got, &code) != MQ_OK || got <= n); break; }
  case 3: mq_stream_finish(a->c, id); break;
  case 4: mq_stream_reset(a->c, id, take()); break;
  case 5: mq_stream_read(a->c, id, b, take(), &got, &code); break;
  case 6: mq_stream_stop(a->c, id, take()); break;
  case 7: a->no_read = !a->no_read; break;
  case 8: if (take() < 32) mq_conn_close(a->c, take(), "x", 1, net.now); break;
  }
}

/* A full packet from [side], whose contents forge_input replaces. */
static void forged_packet(int side) {
  static const uint8_t data[1400];
  app *a = side == CLIENT ? net.cl : net.sv;
  int64_t id; size_t got; uint64_t code;
  if (!a->c || mq_stream_open(a->c, 1, &id) != MQ_OK) return;
  mq_stream_write(a->c, id, data, sizeof data, &got, &code);
  mq_stream_finish(a->c, id);
  forge = forge_input;
  flush_conn(side, a->c);
  forge = NULL;
}

static void limits(void) {
  for (int i = 0; i < 2; i++) {
    mq_endpoint_stats_t st = stats(i);
    MUST(st.buffered <= 4u << 20 && st.conns <= 20 && st.half_open <= 8);
    MUST(st.ids <= 20 * 24);
  }
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size);
int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
  if (!sctx) { sctx = qs_server_ctx(0, NULL); cctx = qs_client_ctx(0); }
  CFG(cfg);
  in = data; left = size;
  unsigned mode = take();
  cfg.max_conns = 20; cfg.max_half_open = 8; cfg.retry_half_open = mode & 4 ? 0 : 6;
  cfg.max_buffered = 2u << 20; cfg.max_send_buffer = 32768;
  setup(mode, &cfg, &cfg);
  collector = fuzz_collect;
  memset(seen, 0, sizeof seen);
  dial_main();
  if (mode & 1) { /* from the first packet: a hostile handshake */
    forge_long = 1; forge = forge_input;
    flush_conn(CLIENT, the_client.c);
    forge_long = 0; forge = NULL;
  } else {
    RUN_UNTIL(the_client.connected && the_server.connected, 5000);
  }
  for (int guard = 0; left > 0 && guard < 300; guard++) {
    unsigned op = take();
    switch (op & 7) {
    case 0: case 1: forged_packet(CLIENT); break;
    case 2: forged_packet(SERVER); break;
    case 3: host_call(net.cl); break;
    case 4: host_call(net.sv); break;
    case 5: { uint64_t ms = 1 + (op >> 3) * 5; RUN_UNTIL(0, ms); break; }
    case 6: net.nat_port = 1000 + (op >> 3); net.cut = 0; break;
    case 7: { /* a raw datagram, or the last real one damaged */
      uint8_t b[1500];
      int to = op >> 3 & 1;
      size_t n = net.last_n[!to];
      memcpy(b, net.last[!to], n);
      if (op >> 4 & 1) { n = take() * 5; memset(b, 0, sizeof b); for (size_t i = 0; i < 40 && i < n; i++) b[i] = (uint8_t)take(); }
      else if (n) b[take() * 6 % n] ^= (uint8_t)take();
      mq_path_t p = path_from(to);
      put(b, n, to, &p, net.now);
      break;
    }
    }
    step(net.now + 5 * MQ_MS);
    limits();
  }
  MUST(teardown() == 0);
  return 0;
}

#ifdef FUZZ_QUIC_STANDALONE
int main(int argc, char **argv) {
  static uint8_t buf[1 << 16];
  if (argc > 1 && strcmp(argv[1], "--runs") != 0) {
    for (int i = 1; i < argc; i++) {
      FILE *f = fopen(argv[i], "rb");
      if (!f) { perror(argv[i]); return 1; }
      size_t n = fread(buf, 1, sizeof buf, f);
      fclose(f);
      LLVMFuzzerTestOneInput(buf, n);
    }
    return 0;
  }
  long runs = argc > 2 ? atol(argv[2]) : 300;
  uint64_t x = 88172645463325252u;
  for (long k = 0; k < runs; k++) {
    size_t n = 1 + (size_t)(x >> 11) % 1500;
    for (size_t i = 0; i < n; i++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; buf[i] = (uint8_t)(x >> 24); }
    LLVMFuzzerTestOneInput(buf, n);
  }
  printf("ok fuzz_quic (%ld inputs)\n", runs);
  return 0;
}
#endif
