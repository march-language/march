/* runtime/march_h3_conn.c over the QUIC engine and the simulated network of
 * test_quic_engine.c.  The client is nghttp3's own, or bytes made by hand
 * where a real client would never send them.  scripts/quic-tls-test.sh --h3
 * builds and runs it. */
#define QUIC_ENGINE_NO_MAIN
#include "test_quic_engine.c"
#include "march_h3_conn.c" /* for its counters */

/* ── The client ───────────────────────────────────────────────────────── */

#define REQS 300
typedef struct {
  int64_t id;
  int status, done, reset;
  uint64_t code;
  size_t rx;
  int bad;            /* a body byte was not the expected one */
  char fields[1024];  /* "name: value\n" for each */
  uint8_t head[64];   /* the body's start */
  size_t body, sent;  /* the request's */
} rq;

static struct {
  nghttp3_conn *h;
  rq r[REQS];
  int n, goaway;
  uint8_t chunk[65536];
} cli;

static rq *rq_of(int64_t id) {
  for (int i = 0; i < cli.n; i++) if (cli.r[i].id == id) return &cli.r[i];
  return NULL;
}
static uint8_t big(size_t i) { return (uint8_t)(i * 13 + (i >> 9)); }

static int c_header(nghttp3_conn *h, int64_t id, int32_t t, nghttp3_rcbuf *n, nghttp3_rcbuf *v,
                    uint8_t f, void *u, void *su) {
  (void)h; (void)t; (void)f; (void)u; (void)su;
  rq *r = rq_of(id);
  nghttp3_vec a = nghttp3_rcbuf_get_buf(n), b = nghttp3_rcbuf_get_buf(v);
  if (a.len == 7 && !memcmp(a.base, ":status", 7)) r->status = atoi((const char *)b.base);
  size_t at = strlen(r->fields);
  if (at + a.len + b.len + 4 < sizeof r->fields)
    snprintf(r->fields + at, sizeof r->fields - at, "%.*s: %.*s\n", (int)a.len, a.base, (int)b.len, b.base);
  return 0;
}
static int c_data(nghttp3_conn *h, int64_t id, const uint8_t *p, size_t n, void *u, void *su) {
  (void)h; (void)u; (void)su;
  rq *r = rq_of(id);
  for (size_t i = 0; i < n; i++) {
    if (r->rx + i < sizeof r->head) r->head[r->rx + i] = p[i];
    if (p[i] != big(r->rx + i)) r->bad = 1;
  }
  r->rx += n;
  return 0;
}
static int c_end(nghttp3_conn *h, int64_t id, void *u, void *su) {
  (void)h; (void)u; (void)su;
  rq_of(id)->done = 1;
  return 0;
}
static int c_goaway(nghttp3_conn *h, int64_t id, void *u) { (void)h; (void)id; (void)u; cli.goaway++; return 0; }

static nghttp3_ssize c_body(nghttp3_conn *h, int64_t id, nghttp3_vec *v, size_t cnt, uint32_t *fl, void *u, void *su) {
  (void)h; (void)cnt; (void)u; (void)su;
  rq *r = rq_of(id);
  size_t n = r->body - r->sent;
  /* big() repeats every 128 KiB; keep it simple with one static block of it. */
  static uint8_t all[1 << 20];
  if (!all[1]) for (size_t i = 0; i < sizeof all; i++) all[i] = big(i);
  MUST(r->body <= sizeof all);
  v[0].base = all + r->sent; v[0].len = n;
  r->sent = r->body;
  *fl |= NGHTTP3_DATA_FLAG_EOF;
  return n ? 1 : 0;
}

static void c_flush(void) {
  while (!the_client.closed) {
    nghttp3_vec v[8];
    int64_t id = -1;
    int fin = 0;
    nghttp3_ssize n = nghttp3_conn_writev_stream(cli.h, &id, &fin, v, 8);
    MUST(n >= 0);
    if (id < 0) return;
    size_t total = 0, all = 0;
    uint64_t code;
    mq_rc rc = MQ_OK;
    for (int i = 0; i < n; i++) all += v[i].len;
    for (int i = 0; i < n; i++) {
      size_t took = 0;
      rc = mq_stream_write(the_client.c, id, v[i].base, v[i].len, &took, &code);
      total += took;
      if (rc != MQ_OK || took < v[i].len) break;
    }
    if (rc != MQ_OK) { nghttp3_conn_shutdown_stream_write(cli.h, id); continue; }
    MUST(nghttp3_conn_add_write_offset(cli.h, id, total) == 0);
    MUST(nghttp3_conn_add_ack_offset(cli.h, id, total) == 0);
    if (total < all) nghttp3_conn_block_stream(cli.h, id);
    else if (fin) mq_stream_finish(the_client.c, id);
  }
}

static void c_collect(app *a) {
  mq_event_t ev;
  while (mq_conn_event(a->c, &ev)) switch (ev.kind) {
    case MQ_EV_CONNECTED: a->connected++; break;
    case MQ_EV_READABLE: {
      uint8_t b[8192];
      size_t got;
      uint64_t code = 0;
      mq_rc rc;
      while ((rc = mq_stream_read(a->c, ev.stream, b, sizeof b, &got, &code)) == MQ_OK || rc == MQ_FIN) {
        if (cli.h) MUST(nghttp3_conn_read_stream2(cli.h, ev.stream, b, got, rc == MQ_FIN, net.now) >= 0);
        if (rc == MQ_FIN) break;
      }
      rq *r = rq_of(ev.stream);
      if (rc == MQ_RESET && r) { r->reset = 1; r->code = code; }
      break;
    }
    case MQ_EV_WRITABLE: if (cli.h) nghttp3_conn_unblock_stream(cli.h, ev.stream); break;
    case MQ_EV_STOPPED:
      if (cli.h) nghttp3_conn_shutdown_stream_write(cli.h, ev.stream);
      mq_stream_reset(a->c, ev.stream, 0x10c);
      break;
    case MQ_EV_CLOSED: {
      const char *why = NULL;
      a->closed = 1;
      a->why = mq_conn_closed(a->c, &a->code, &why);
      snprintf(a->reason, sizeof a->reason, "%s", why ? why : "");
      break;
    }
    default: break;
  }
  if (cli.h) c_flush();
}

/* ── The server ───────────────────────────────────────────────────────── */

static struct {
  march_h3_conn_t *h;
  march_h3_config_t cfg;
  int hold;                       /* keep requests instead of answering */
  march_h2_request_t *held[REQS];
  int nheld, served, done;
  char last[2048];                /* the last request: "METHOD path\nname: value\n..." */
  size_t peak_bodies;
  size_t big_len;                 /* what /big answers */
} srv;

static void answer(march_h2_request_t *r) {
  static const march_h2_field_t f[] = {
    {"Content-Type", 12, "text/plain", 10}, {"Connection", 10, "close", 5},
    {"Set-Cookie", 10, "a=1", 3}, {"Content-Length", 14, "7", 1}};
  static uint8_t *bytes;
  static size_t have;
  if (srv.big_len > have) {
    bytes = realloc(bytes, have = srv.big_len);
    MUST(bytes);
    for (size_t i = 0; i < have; i++) bytes[i] = big(i);
  }
  int status = 200;
  const uint8_t *b = r->body;
  size_t n = r->body_len;
  if (r->path_len == 4 && !memcmp(r->path, "/big", 4)) { b = bytes; n = srv.big_len; }
  if (r->path_len == 4 && !memcmp(r->path, "/204", 4)) status = 204;
  if (r->path_len == 4 && !memcmp(r->path, "/304", 4)) status = 304;
  if (r->path_len == 4 && !memcmp(r->path, "/bad", 4)) {
    march_h2_field_t bad = {"X-A", 3, "x\r\ny: z", 7};
    march_h3_conn_respond(srv.h, r->stream_id, 200, &bad, 1, b, n, r->head, net.now);
  } else if (r->path_len == 6 && !memcmp(r->path, "/panic", 6)) {
    march_h3_conn_reset(srv.h, r->stream_id, net.now);
  } else {
    march_h3_conn_respond(srv.h, r->stream_id, status, f, 4, b, n, r->head, net.now);
  }
  march_h2_request_free(r);
  srv.served++;
}

static void s_collect(app *a) {
  if (!srv.h) { MUST((srv.h = march_h3_conn_new(&srv.cfg, a->c, net.now))); a->connected++; }
  march_h3_conn_run(srv.h, net.now);
  if (march_h3_conn_deadline(srv.h) <= net.now) march_h3_conn_tick(srv.h, net.now);
  if (srv.h->bodies > srv.peak_bodies) srv.peak_bodies = srv.h->bodies;
  march_h2_request_t *r;
  while ((r = march_h3_conn_next_request(srv.h))) {
    int k = snprintf(srv.last, sizeof srv.last, "%.*s %.*s\n", (int)r->method_len, r->method, (int)r->path_len, r->path);
    for (size_t i = 0; i < r->nfields; i++)
      k += snprintf(srv.last + k, sizeof srv.last - (size_t)k, "%.*s: %.*s\n", (int)r->fields[i].name_len,
                    r->fields[i].name, (int)r->fields[i].value_len, r->fields[i].value);
    if (cli.h) for (size_t i = 0; i < r->body_len; i++) MUST(r->body[i] == big(i));
    if (srv.hold) { MUST(srv.nheld < REQS); srv.held[srv.nheld++] = r; }
    else answer(r);
  }
  if (march_h3_conn_done(srv.h, net.now)) srv.done = 1;
}
static void release_held(void) {
  for (int i = 0; i < srv.nheld; i++) answer(srv.held[i]);
  srv.nheld = 0;
}
static void collect_h3(app *a) { if (a->side == SERVER) s_collect(a); else c_collect(a); }

/* ── Setting up ───────────────────────────────────────────────────────── */

static uint32_t max_resets;      /* 0: the engine's own */
static int h3_open(uint64_t seed, int own_client) {
  mq_config_t g;
  MUST(mq_config_default(&g) == 0);
  g.conn_window = g.max_streams_bidi * g.stream_window;   /* as march_h3_config_t asks */
  if (max_resets) g.max_resets = max_resets;
  setup(seed, &g, NULL);
  collector = collect_h3;
  memset(&cli, 0, sizeof cli);
  if (!srv.cfg.max_request_bytes) march_h3_config_default(&srv.cfg, 1 << 20);
  march_h3_config_t keep = srv.cfg;
  size_t big_len = srv.big_len;
  int hold = srv.hold;
  memset(&srv, 0, sizeof srv);
  srv.cfg = keep; srv.big_len = big_len; srv.hold = hold;
  CHECK(open_pair() == 0);
  if (!own_client) return 0;
  nghttp3_callbacks cb = {.recv_header = c_header, .recv_data = c_data, .end_stream = c_end, .shutdown = c_goaway};
  nghttp3_settings st;
  nghttp3_settings_default(&st);
  st.qpack_max_dtable_capacity = 4096;
  st.qpack_encoder_max_dtable_capacity = 4096;
  st.qpack_blocked_streams = 16;
  MUST(nghttp3_conn_client_new(&cli.h, &cb, &st, nghttp3_mem_default(), NULL) == 0);
  int64_t s[3];
  for (int i = 0; i < 3; i++) CHECK(mq_stream_open(the_client.c, 1, &s[i]) == MQ_OK);
  CHECK(nghttp3_conn_bind_control_stream(cli.h, s[0]) == 0);
  CHECK(nghttp3_conn_bind_qpack_streams(cli.h, s[1], s[2]) == 0);
  return 0;
}
static int h3_close(void) {
  for (int i = 0; i < srv.nheld; i++) march_h2_request_free(srv.held[i]);
  if (srv.h) {
    march_h3_conn_free(srv.h);
  }
  if (cli.h) nghttp3_conn_del(cli.h);
  cli.h = NULL;
  memset(&srv, 0, sizeof srv);
  collector = collect;
  return teardown();
}

#define NVS(n, v) {(const uint8_t *)n, (const uint8_t *)v, sizeof n - 1, strlen(v), NGHTTP3_NV_FLAG_NONE}
static rq *ask(const char *method, const char *path, size_t body, const nghttp3_nv *more, size_t nmore) {
  nghttp3_nv nv[80] = {NVS(":method", method), NVS(":scheme", "https"), NVS(":authority", "localhost"), NVS(":path", path)};
  MUST(nmore <= 70 && cli.n < REQS);
  for (size_t i = 0; i < nmore; i++) nv[4 + i] = more[i];
  rq *r = &cli.r[cli.n];
  memset(r, 0, sizeof *r);
  if (mq_stream_open(the_client.c, 0, &r->id) != MQ_OK) return NULL;
  cli.n++;
  r->body = body;
  nghttp3_data_reader dr = {c_body};
  MUST(nghttp3_conn_submit_request(cli.h, r->id, nv, 4 + nmore, body ? &dr : NULL, NULL) == 0);
  c_flush();
  return r;
}
static int all_done(void) {
  for (int i = 0; i < cli.n; i++) if (!cli.r[i].done && !cli.r[i].reset) return 0;
  return 1;
}
/* Time in small steps, for timeouts only the HTTP/3 layer knows of. */
#define WAIT(cond, ms) do { for (int w_ = 0; w_ < (ms) / 50 && !(cond); w_++) RUN_UNTIL(cond, 50); } while (0)

/* ── Cases: requests ──────────────────────────────────────────────────── */

static int case_get(uint64_t seed) {
  CHECK(h3_open(seed, 1) == 0);
  nghttp3_nv m[] = {NVS("cookie", "a=1"), NVS("accept", "*/*"), NVS("cookie", "b=2")};
  rq *r = ask("GET", "/x?y=1", 0, m, 3);
  RUN_UNTIL(all_done(), 5000);
  CHECK(r->done && r->status == 200 && r->rx == 0);
  CHECK(!strcmp(srv.last, "GET /x?y=1\nhost: localhost\ncookie: a=1; b=2\naccept: */*\n"));
  CHECK(strstr(r->fields, "content-type: text/plain\n") && strstr(r->fields, "set-cookie: a=1\n"));
  CHECK(strstr(r->fields, "content-length: 0\n") && strstr(r->fields, "date: "));
  CHECK(!strstr(r->fields, "connection") && !strstr(r->fields, "content-length: 7"));
  CHECK(march_h3_conn_open_streams(srv.h) == 0 && srv.h->out_pending == 0);
  return h3_close();
}

static int case_bodiless(uint64_t seed) {
  srv.big_len = 5000;
  CHECK(h3_open(seed, 1) == 0);
  rq *h = ask("HEAD", "/big", 0, NULL, 0), *a = ask("GET", "/204", 0, NULL, 0), *b = ask("GET", "/304", 0, NULL, 0),
     *c = ask("GET", "/bad", 0, NULL, 0), *d = ask("GET", "/panic", 0, NULL, 0), *e = ask("GET", "/big", 0, NULL, 0);
  RUN_UNTIL(all_done(), 5000);
  CHECK(h->done && h->status == 200 && h->rx == 0 && strstr(h->fields, "content-length: 7\n"));
  CHECK(a->status == 204 && a->rx == 0 && !strstr(a->fields, "content-length"));
  CHECK(b->status == 304 && b->rx == 0);
  CHECK(c->status == 500 && !strstr(c->fields, "y: z"));
  CHECK(d->reset && d->code == NGHTTP3_H3_INTERNAL_ERROR);
  CHECK(e->status == 200 && e->rx == 5000 && !e->bad);
  CHECK(srv.h->nreq == 0 && !the_client.closed);
  return h3_close();
}

/* Loss, duplication and reordering, with bodies both ways. */
static int case_load(uint64_t seed) {
  srv.big_len = 100000;
  CHECK(h3_open(seed, 1) == 0);
  net.loss = (int)(seed % 8); net.dup = 5; net.jitter_ms = 30;
  int asked = 0;
  for (int round = 0; round < 4000 && !(asked == 200 && all_done()); round++) {
    while (asked < 200 && ask(asked % 3 ? "GET" : "POST", asked % 5 ? "/echo" : "/big",
                              asked % 3 ? 0 : 20000 + (size_t)asked * 100, NULL, 0)) asked++;
    RUN_UNTIL(all_done(), 50);
  }
  CHECK(asked == 200 && all_done());
  for (int i = 0; i < 200; i++) {
    rq *r = &cli.r[i];
    size_t want = i % 5 == 0 ? 100000 : i % 3 ? 0 : 20000 + (size_t)i * 100;
    CHECK(r->done && r->status == 200 && !r->bad && r->rx == want);
  }
  CHECK(srv.served == 200 && srv.h->nreq == 0 && srv.h->bodies == 0 && srv.h->out_pending == 0);
  return h3_close();
}

/* Eight uploads of 900 KB against 1 MiB of room for bodies. */
static int case_body_budget(uint64_t seed) {
  CHECK(h3_open(seed, 1) == 0);
  net.loss = (int)(seed % 3);
  for (int i = 0; i < 8; i++) CHECK(ask("POST", "/echo", 900000, NULL, 0));
  RUN_UNTIL(all_done(), 120000);
  for (int i = 0; i < 8; i++) CHECK(cli.r[i].done && cli.r[i].status == 200 && cli.r[i].rx == 900000 && !cli.r[i].bad);
  CHECK(srv.peak_bodies > 900000 && srv.peak_bodies <= 2 * (1 << 20) + 16384);
  return h3_close();
}

static int case_too_large(uint64_t seed) {
  march_h3_config_default(&srv.cfg, 10000);
  CHECK(h3_open(seed, 1) == 0);
  nghttp3_nv cl[] = {NVS("content-length", "20000")};
  static char fat[9000];
  memset(fat, 'a', sizeof fat - 1);
  rq *a = ask("POST", "/a", 20000, cl, 1);              /* says so */
  rq *b = ask("POST", "/b", 20000, NULL, 0);            /* does not */
  nghttp3_nv m[70];
  for (int i = 0; i < 70; i++) m[i] = (nghttp3_nv)NVS("x-many", "1");
  rq *c = ask("GET", "/c", 0, m, 70);                   /* too many fields */
  for (int i = 0; i < 10; i++) m[i] = (nghttp3_nv)NVS("x-fat", fat);
  rq *d = ask("GET", "/d", 0, m, 10);                   /* a header list over the limit */
  nghttp3_nv host[] = {NVS("host", "elsewhere")};
  rq *e = ask("GET", "/e", 0, host, 1);                 /* a host that is not the authority */
  rq *ok = ask("GET", "/ok", 0, NULL, 0);
  RUN_UNTIL(all_done(), 5000);
  CHECK(a->status == 413 && b->status == 413 && c->status == 431 && d->status == 431 && e->status == 400);
  CHECK(ok->status == 200 && srv.served == 1 && !the_client.closed);
  CHECK(srv.h->nreq == 0 && srv.h->bodies == 0);
  return h3_close();
}

/* The client gives up: before its body is whole, and while a handler works. */
static int case_cancel(uint64_t seed) {
  srv.hold = 1;
  srv.big_len = 2000000;
  CHECK(h3_open(seed, 1) == 0);
  rq *a = ask("GET", "/big", 0, NULL, 0), *b = ask("GET", "/ok", 0, NULL, 0);
  RUN_UNTIL(srv.nheld == 2, 5000);
  CHECK(srv.nheld == 2);
  mq_stream_stop(the_client.c, a->id, NGHTTP3_H3_REQUEST_CANCELLED);
  RUN_UNTIL(0, 200);
  CHECK(march_h3_conn_open_streams(srv.h) == 2);        /* the handlers still have them */
  release_held();
  RUN_UNTIL(b->done, 5000);
  CHECK(b->status == 200 && srv.h->nreq == 0 && srv.h->out_pending == 0);
  srv.hold = 0;
  rq *up = ask("POST", "/up", 1000000, NULL, 0);
  RUN_UNTIL(srv.h->bodies > 0, 5000);
  mq_stream_reset(the_client.c, up->id, NGHTTP3_H3_REQUEST_CANCELLED);
  rq *mid = ask("GET", "/big", 0, NULL, 0);
  RUN_UNTIL(mid->rx > 0, 5000);
  mq_stream_stop(the_client.c, mid->id, NGHTTP3_H3_REQUEST_CANCELLED);
  RUN_UNTIL(srv.h->nreq == 0, 5000);
  CHECK(srv.h->nreq == 0 && srv.h->bodies == 0 && srv.h->out_pending == 0 && !the_client.closed);
  return h3_close();
}

/* Requests cancelled as soon as they are whole (CVE-2023-44487): their handlers
 * run on, so the engine's reset budget has to end the connection. */
static int case_rapid_reset(uint64_t seed) {
  max_resets = 50;
  srv.hold = 1;
  int rc = h3_open(seed, 1);
  max_resets = 0;
  CHECK(rc == 0);
  for (int i = 0; i < 280 && !the_client.closed; i++) {
    rq *r = ask("GET", "/x", 0, NULL, 0);
    int had = srv.nheld;
    CHECK(r);
    RUN_UNTIL(srv.nheld > had || the_client.closed, 1000);
    mq_stream_stop(the_client.c, r->id, NGHTTP3_H3_REQUEST_CANCELLED);
  }
  RUN_UNTIL(the_client.closed, 1000);
  CHECK(the_client.closed && srv.nheld >= 40 && srv.nheld <= 60);
  CHECK(march_h3_conn_open_streams(srv.h) == (uint32_t)srv.nheld);   /* counted while a handler has it */
  release_held();
  CHECK(march_h3_conn_open_streams(srv.h) == 0 && march_h3_conn_done(srv.h, net.now));
  return h3_close();
}

static int case_shutdown(uint64_t seed) {
  srv.hold = 1;
  srv.big_len = 300000;
  CHECK(h3_open(seed, 1) == 0);
  net.loss = (int)(seed % 5);
  rq *a = ask("GET", "/big", 0, NULL, 0);
  RUN_UNTIL(srv.nheld == 1, 5000);
  march_h3_conn_shutdown(srv.h, net.now);
  rq *late = ask("GET", "/late", 0, NULL, 0);           /* sent before the GOAWAY arrives */
  RUN_UNTIL(late->reset, 5000);
  CHECK(late->reset && late->code == NGHTTP3_H3_REQUEST_REJECTED && cli.goaway == 1 && !srv.done);
  release_held();
  RUN_UNTIL(the_client.closed, 20000);
  CHECK(srv.done && a->done && a->rx == 300000 && !a->bad);
  CHECK(the_client.why == MQ_CLOSED_PEER && the_client.code == NGHTTP3_H3_NO_ERROR);
  return h3_close();
}

/* ── Cases: bytes made by hand ────────────────────────────────────────── */

typedef struct { uint8_t b[70000]; size_t n; } bytes;
static void add(bytes *x, const void *p, size_t n) { MUST(x->n + n <= sizeof x->b); memcpy(x->b + x->n, p, n); x->n += n; }
static void add_varint(bytes *x, uint64_t v) { uint8_t t[8]; add(x, t, varint(t, v)); }
static void frame(bytes *x, uint64_t type, const void *p, size_t n) { add_varint(x, type); add_varint(x, n); add(x, p, n); }
/* A literal field line without a name reference (RFC 9204 §4.5.6). */
static void field(bytes *x, const char *name, const char *value) {
  size_t nl = strlen(name), vl = strlen(value);
  uint8_t t[2] = {0x27, 0};
  if (nl < 7) { t[0] = (uint8_t)(0x20 | nl); add(x, t, 1); } else { t[1] = (uint8_t)(nl - 7); add(x, t, 2); }
  add(x, name, nl);
  if (vl < 127) { t[0] = (uint8_t)vl; add(x, t, 1); }
  else {
    size_t rest = vl - 127;
    t[0] = 127; add(x, t, 1);
    while (rest >= 128) { t[0] = (uint8_t)(rest % 128 + 128); add(x, t, 1); rest /= 128; }
    t[0] = (uint8_t)rest; add(x, t, 1);
  }
  add(x, value, vl);
}
static void block(bytes *x) { x->n = 0; add(x, "\0\0", 2); }
static void usual(bytes *x) {
  block(x);
  field(x, ":method", "GET"); field(x, ":scheme", "https"); field(x, ":authority", "h"); field(x, ":path", "/");
}
static int64_t raw(int uni, const bytes *x, int fin) {
  int64_t id;
  size_t took;
  uint64_t code;
  MUST(mq_stream_open(the_client.c, uni, &id) == MQ_OK);
  MUST(mq_stream_write(the_client.c, id, x->b, x->n, &took, &code) == MQ_OK && took == x->n);
  if (fin) mq_stream_finish(the_client.c, id);
  return id;
}
static int64_t raw_control(void) {
  static bytes x;
  x.n = 0;
  add(&x, "\0", 1);
  frame(&x, 4, "", 0);
  return raw(1, &x, 0);
}
/* Does [x], sent as one request, end the connection with [code]? */
static int request_ends(uint64_t seed, const bytes *x, uint64_t code) {
  CHECK(h3_open(seed, 0) == 0);
  raw_control();
  raw(0, x, 1);
  RUN_UNTIL(the_client.closed, 3000);
  if (!the_client.closed || the_client.code != code)
    fprintf(stderr, "  closed %d, code %#lx (%s), want %#lx\n", the_client.closed,
            (unsigned long)the_client.code, the_client.reason, (unsigned long)code);
  CHECK(the_client.closed && the_client.why == MQ_CLOSED_PEER && the_client.code == code);
  CHECK(srv.served == 0);
  return h3_close();
}

static int case_malformed(uint64_t seed) {
  static bytes h, x;
  static const char *const extra[][2] = {
    {"X-Upper", "1"}, {"connection", "close"}, {"transfer-encoding", "chunked"}, {"te", "gzip"},
    {":path", "/again"}, {":other", "1"}, {"content-length", "5"}, {"content-length", "x"}};
  for (size_t i = 0; i < sizeof extra / sizeof *extra; i++) {
    usual(&h);
    field(&h, extra[i][0], extra[i][1]);
    x.n = 0; frame(&x, 1, h.b, h.n);
    if (request_ends(seed, &x, NGHTTP3_H3_MESSAGE_ERROR) != 0) { fprintf(stderr, "  with %s: %s\n", extra[i][0], extra[i][1]); return 1; }
  }
  static const char *const missing[][3][2] = {
    {{":method", "GET"}, {":scheme", "https"}, {":authority", "h"}},
    {{":method", "GET"}, {":path", "/"}, {":authority", "h"}},
    {{":scheme", "https"}, {":path", "/"}, {":authority", "h"}},
    {{":method", "CONNECT"}, {":scheme", "https"}, {":authority", "h"}}};
  for (size_t i = 0; i < 4; i++) {
    block(&h);
    for (int k = 0; k < 3; k++) field(&h, missing[i][k][0], missing[i][k][1]);
    x.n = 0; frame(&x, 1, h.b, h.n);
    CHECK(request_ends(seed, &x, NGHTTP3_H3_MESSAGE_ERROR) == 0);
  }
  return 0;
}

/* What our own check refuses and nghttp3's does not costs only the stream, and
 * a field with a control byte never reaches a handler. */
static int case_smuggled(uint64_t seed) {
  static bytes h, x;
  CHECK(h3_open(seed, 0) == 0);
  raw_control();
  usual(&h);
  field(&h, "x-a", "1\r\ny: 2");
  field(&h, "x-b", "3");
  x.n = 0; frame(&x, 1, h.b, h.n);
  raw(0, &x, 1);
  RUN_UNTIL(srv.served, 3000);
  CHECK(srv.served <= 1 && !strstr(srv.last, "x-a") && !strstr(srv.last, "y: 2"));
  if (srv.served) CHECK(strstr(srv.last, "x-b: 3"));
  block(&h);
  field(&h, ":method", "GET"); field(&h, ":scheme", "ftp"); field(&h, ":authority", "h"); field(&h, ":path", "/");
  x.n = 0; frame(&x, 1, h.b, h.n);
  int before = srv.served;
  rq *f = &cli.r[cli.n++];
  f->id = raw(0, &x, 1);
  RUN_UNTIL(f->reset, 500);
  CHECK(f->reset && f->code == NGHTTP3_H3_MESSAGE_ERROR);
  /* A stream that ends with no request on it. */
  x.n = 0;
  rq *e = &cli.r[cli.n++];
  e->id = raw(0, &x, 1);
  RUN_UNTIL(e->reset, 500);
  CHECK(e->reset && e->code == NGHTTP3_H3_REQUEST_INCOMPLETE);
  CHECK(srv.served == before && !the_client.closed && srv.h->nreq == 0);
  return h3_close();
}

/* A length over the limit is answered before any of the body arrives. */
static int case_length_only(uint64_t seed) {
  static bytes h, x;
  march_h3_config_default(&srv.cfg, 10000);
  CHECK(h3_open(seed, 0) == 0);
  raw_control();
  usual(&h);
  field(&h, "content-length", "20000");
  x.n = 0; frame(&x, 1, h.b, h.n);
  raw(0, &x, 0);
  RUN_UNTIL(srv.h && srv.h->opened == 1 && srv.h->nreq == 0, 1000);
  CHECK(srv.h->opened == 1 && srv.h->nreq == 0 && srv.served == 0 && !the_client.closed);
  return h3_close();
}

static int case_frames(uint64_t seed) {
  static bytes h, x;
  usual(&h);
  x.n = 0; frame(&x, 0, "abc", 3);                                    /* DATA before HEADERS */
  CHECK(request_ends(seed, &x, NGHTTP3_H3_FRAME_UNEXPECTED) == 0);
  x.n = 0; frame(&x, 4, "", 0);                                       /* SETTINGS on a request */
  CHECK(request_ends(seed, &x, NGHTTP3_H3_FRAME_UNEXPECTED) == 0);
  x.n = 0; add(&x, "\x01\x20\0\0", 4);                                /* cut short */
  CHECK(request_ends(seed, &x, NGHTTP3_H3_FRAME_ERROR) == 0);
  x.n = 0; frame(&x, 1, "\x05\0\x80", 3);                             /* waits for an insert that never came */
  CHECK(request_ends(seed, &x, NGHTTP3_QPACK_DECOMPRESSION_FAILED) == 0);
  /* A header list far past the limit: nghttp3 resets the stream, and no 431. */
  static char fat[60001];
  memset(fat, 'a', 60000);
  block(&h);
  field(&h, "x-fat", fat);
  march_h3_config_default(&srv.cfg, 1 << 20);
  srv.cfg.max_header_list = 8000;
  x.n = 0; frame(&x, 1, h.b, h.n);
  CHECK(h3_open(seed, 1) == 0);
  rq *r = &cli.r[cli.n++];
  r->id = raw(0, &x, 1);
  RUN_UNTIL(r->reset, 3000);
  CHECK(r->reset && r->code == NGHTTP3_H3_EXCESSIVE_LOAD && r->status == 0);
  CHECK(!the_client.closed && srv.served == 0 && srv.h->nreq == 0);
  return h3_close();
}

static int control_ends(uint64_t seed, const bytes *one, const bytes *two, int fin, uint64_t code) {
  CHECK(h3_open(seed, 0) == 0);
  raw(1, one, fin);
  if (two) raw(1, two, 0);
  RUN_UNTIL(the_client.closed, 3000);
  if (the_client.code != code) fprintf(stderr, "  code %#lx, want %#lx\n", (unsigned long)the_client.code, (unsigned long)code);
  CHECK(the_client.closed && the_client.code == code);
  return h3_close();
}
static int case_control(uint64_t seed) {
  static bytes a, b;
  a.n = 0; add(&a, "\0", 1); frame(&a, 4, "", 0);
  CHECK(control_ends(seed, &a, &a, 0, NGHTTP3_H3_STREAM_CREATION_ERROR) == 0); /* two control streams */
  CHECK(control_ends(seed, &a, NULL, 1, NGHTTP3_H3_CLOSED_CRITICAL_STREAM) == 0);
  b.n = 0; add(&b, "\0", 1); frame(&b, 0, "x", 1);                    /* SETTINGS is not first */
  CHECK(control_ends(seed, &b, NULL, 0, NGHTTP3_H3_MISSING_SETTINGS) == 0);
  b = a;
  add_varint(&b, 0xF0700);                                            /* PRIORITY_UPDATE of a stream it may not open */
  bytes *p = &b; add_varint(p, 9); add_varint(p, 1000000); add(p, "u", 1);
  CHECK(control_ends(seed, &b, NULL, 0, NGHTTP3_H3_ID_ERROR) == 0);
  /* A reset does as an end does. */
  CHECK(h3_open(seed, 0) == 0);
  int64_t id = raw_control();
  RUN_UNTIL(0, 100);
  mq_stream_reset(the_client.c, id, 0x10c);
  RUN_UNTIL(the_client.closed, 3000);
  CHECK(the_client.closed && the_client.code == NGHTTP3_H3_CLOSED_CRITICAL_STREAM);
  return h3_close();
}

/* Streams and frames of unknown types are ignored (RFC 9114 §9). */
static int case_grease(uint64_t seed) {
  static bytes h, x;
  CHECK(h3_open(seed, 0) == 0);
  raw_control();
  x.n = 0; add_varint(&x, 0x21 + 31 * 1000); add(&x, "whatever", 8);
  for (int i = 0; i < 5; i++) raw(1, &x, i & 1);
  x.n = 0;
  raw(1, &x, 1);                                /* ends before it says its type */
  usual(&h);
  x.n = 0; frame(&x, 0x21, "zz", 2); frame(&x, 1, h.b, h.n); frame(&x, 0x21 + 31, "", 0);
  raw(0, &x, 1);
  RUN_UNTIL(srv.served == 1, 3000);
  RUN_UNTIL(0, 200);
  CHECK(srv.served == 1 && !the_client.closed);
  CHECK(srv.h->first && !srv.h->first->next);   /* only the control stream is still known */
  return h3_close();
}

static int case_timeouts(uint64_t seed) {
  static bytes h, x;
  march_h3_config_default(&srv.cfg, 1 << 20);
  srv.cfg.header_ns = 2000 * MQ_MS; srv.cfg.progress_ns = 3000 * MQ_MS; srv.cfg.idle_ns = 5000 * MQ_MS;
  CHECK(h3_open(seed, 0) == 0);
  raw_control();
  /* Headers that drip in for ever. */
  x.n = 0; add(&x, "\x01\x40\xff\0\0\x27\x64", 7);   /* 255 bytes to come, first a name of 107 */
  int64_t id = raw(0, &x, 0);
  uint64_t t0 = net.now, code = 0;
  size_t took;
  int stopped = 0;
  for (int i = 0; i < 80 && !stopped; i++) {
    RUN_UNTIL(0, 50);
    if (i == 0) RUN_UNTIL(srv.h->nreq == 1, 1000);
    if (mq_stream_write(the_client.c, id, (const uint8_t *)"a", 1, &took, &code) != MQ_OK) stopped = 1;
    if (srv.h->nreq == 0) stopped = 1;
  }
  CHECK(!the_client.closed);
  CHECK(stopped && net.now - t0 >= 1900 * MQ_MS && net.now - t0 < 2300 * MQ_MS);
  /* A body that stops. */
  usual(&h);
  x.n = 0; frame(&x, 1, h.b, h.n); add(&x, "\0\x20zz", 4);
  raw(0, &x, 0);
  RUN_UNTIL(srv.h->nreq == 1, 1000);
  WAIT(srv.h->nreq == 0, 2500);
  CHECK(srv.h->nreq == 1);
  WAIT(srv.h->nreq == 0, 1000);
  CHECK(srv.h->nreq == 0 && !the_client.closed);
  /* Nothing at all: a GOAWAY, and the end. */
  WAIT(the_client.closed, 4500);
  CHECK(!the_client.closed);
  WAIT(the_client.closed, 5000);
  CHECK(the_client.closed && the_client.code == NGHTTP3_H3_NO_ERROR);
  return h3_close();
}

/* A peer that takes the response and never acknowledges it cannot hold up a stop. */
static int case_stop_unacked(uint64_t seed) {
  march_h3_config_default(&srv.cfg, 1 << 20);
  srv.cfg.progress_ns = 3000 * MQ_MS;
  srv.hold = 1;
  CHECK(h3_open(seed, 1) == 0);
  ask("GET", "/x", 0, NULL, 0);
  RUN_UNTIL(srv.nheld == 1, 1000);
  net.cut = 1 << CLIENT;
  march_h3_conn_shutdown(srv.h, net.now);
  release_held();
  WAIT(srv.done, 2000);
  CHECK(!srv.done);
  WAIT(srv.done, 2000);
  CHECK(srv.done);
  return h3_close();
}

/* Anything at all on any stream: no crash, no leak, no hang. */
static int case_junk(uint64_t seed) {
  static bytes h, x;
  CHECK(h3_open(seed, 0) == 0);
  if (seed & 1) raw_control();
  for (int i = 0; i < 40 && !the_client.closed; i++) {
    usual(&h);
    field(&h, "cookie", "a=1");
    x.n = 0;
    if (rnd() % 4 == 0) add_varint(&x, rnd() % 5);
    frame(&x, rnd() % 3 ? 1 : rnd() % 16, h.b, h.n);
    if (rnd() % 2) frame(&x, 0, "hello", 5);
    for (uint32_t k = rnd() % 4; k > 0; k--) x.b[rnd() % x.n] = (uint8_t)rnd();
    if (rnd() % 3 == 0) x.n = 1 + rnd() % x.n;
    int64_t id;
    size_t took;
    uint64_t code;
    if (mq_stream_open(the_client.c, rnd() % 3 == 0, &id) != MQ_OK) break;
    if (mq_stream_write(the_client.c, id, x.b, x.n, &took, &code) != MQ_OK) break;
    switch (rnd() % 4) {
    case 0: mq_stream_reset(the_client.c, id, rnd() % 1000); break;
    case 1: break;
    default: mq_stream_finish(the_client.c, id);
    }
    RUN_UNTIL(0, rnd() % 40);
  }
  RUN_UNTIL(0, 500);
  return h3_close();
}

static const struct { const char *name; int (*run)(uint64_t); int seeds; } h3_cases[] = {
  {"get", case_get, 3},
  {"bodiless", case_bodiless, 2},
  {"load", case_load, 16},
  {"body_budget", case_body_budget, 3},
  {"too_large", case_too_large, 2},
  {"cancel", case_cancel, 3},
  {"rapid_reset", case_rapid_reset, 1},
  {"shutdown", case_shutdown, 10},
  {"malformed", case_malformed, 1},
  {"smuggled", case_smuggled, 1},
  {"length_only", case_length_only, 1},
  {"frames", case_frames, 1},
  {"control", case_control, 1},
  {"grease", case_grease, 1},
  {"timeouts", case_timeouts, 1},
  {"stop_unacked", case_stop_unacked, 1},
  {"junk", case_junk, 300},
};

int main(int argc, char **argv) {
  const char *only = NULL;
  long seeds = 0, one = -1;
  for (int i = 1; i < argc; i += 2) {
    if (i + 1 < argc && !strcmp(argv[i], "--only")) only = argv[i + 1];
    else if (i + 1 < argc && !strcmp(argv[i], "--seeds")) seeds = atol(argv[i + 1]);
    else if (i + 1 < argc && !strcmp(argv[i], "--seed")) one = atol(argv[i + 1]);
    else { fprintf(stderr, "usage: %s [--only CASE] [--seeds N] [--seed N]\n", argv[0]); return 2; }
  }
  sctx = qs_server_ctx(0, NULL);
  cctx = qs_client_ctx(0);
  int failed = 0, ran = 0;
  for (size_t i = 0; i < sizeof h3_cases / sizeof *h3_cases; i++) {
    if (only && strcmp(only, h3_cases[i].name)) continue;
    ran++;
    long from = one >= 0 ? one : 0, n = one >= 0 ? 1 : seeds ? seeds : h3_cases[i].seeds, s;
    for (s = from; s < from + n; s++) if (h3_cases[i].run((uint64_t)s) != 0) break;
    if (s < from + n) { printf("FAIL %s (seed %ld)\n", h3_cases[i].name, s); failed = 1; break; }
    printf("ok %s\n", h3_cases[i].name);
    fflush(stdout);
  }
  march_h2_thread_done();
  SSL_CTX_free(sctx);
  SSL_CTX_free(cctx);
  if (!ran) { fprintf(stderr, "no such case\n"); return 2; }
  return failed;
}
