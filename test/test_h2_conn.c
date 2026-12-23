/* test/test_h2_conn.c — the HTTP/2 server connection engine (march_h2_conn.c).
 *
 *   cc -std=gnu11 -Wall -Wextra -I../runtime -O2 -o test_h2_conn test_h2_conn.c \
 *      ../runtime/march_h2_conn.c ../runtime/march_hpack.c ../runtime/march_h2_frame.c
 *
 * A scripted client: frames are written with the codec's own writers and an
 * HPACK encoder, fed to the engine, and the engine's output is read back
 * frame by frame and checked (types, flags, error codes, decoded headers).
 * Each case also checks that the connection still serves a request after
 * the stream errors it provokes, which is what keeps HPACK honest.
 */

#include "march_h2_conn.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_total = 0, g_failed = 0;

#define CHECK(cond)                                                            \
    do {                                                                       \
        g_total++;                                                             \
        if (!(cond)) {                                                         \
            g_failed++;                                                        \
            fprintf(stderr, "FAIL [%s:%d] %s\n", __FILE__, __LINE__, #cond);   \
        }                                                                      \
    } while (0)

/* ── The client side ─────────────────────────────────────────────────── */

typedef struct {
    march_h2_conn_t      *c;
    march_hpack_encoder_t enc;    /* client → server header blocks */
    march_hpack_decoder_t dec;    /* server → client header blocks */
} cli_t;

typedef struct { char name[64]; char value[256]; } hdr_t;

typedef struct {
    uint8_t  type, flags;
    uint32_t sid;
    uint8_t *payload;
    size_t   len;
    uint32_t code;               /* RST_STREAM, GOAWAY */
    uint32_t inc;                /* WINDOW_UPDATE */
    hdr_t    h[32];              /* HEADERS, decoded */
    int      nh;
} frame_t;

static frame_t g_frames[512];
static int     g_nframes;

static int collect(void *ud, const uint8_t *n, size_t nl, const uint8_t *v, size_t vl, int ni) {
    (void)ni;
    frame_t *f = ud;
    if (f->nh < 32) {
        snprintf(f->h[f->nh].name, sizeof f->h[0].name, "%.*s", (int)nl, n);
        snprintf(f->h[f->nh].value, sizeof f->h[0].value, "%.*s", (int)vl, v);
        f->nh++;
    }
    return 0;
}

static uint32_t rd32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

/* Take everything the engine has to send and split it into frames. */
static void drain(cli_t *k) {
    for (int i = 0; i < g_nframes; i++) free(g_frames[i].payload);
    g_nframes = 0;
    size_t len;
    const uint8_t *p = march_h2_conn_output(k->c, &len);
    size_t off = 0;
    while (off + 9 <= len && g_nframes < 512) {
        march_h2_frame_header_t h;
        march_h2_read_frame_header(p + off, &h);
        frame_t *f = &g_frames[g_nframes++];
        memset(f, 0, sizeof *f);
        f->type = h.type; f->flags = h.flags; f->sid = h.stream_id; f->len = h.length;
        f->payload = malloc(h.length + 1);
        memcpy(f->payload, p + off + 9, h.length);
        if (h.type == MARCH_H2_RST_STREAM) f->code = rd32(f->payload);
        if (h.type == MARCH_H2_GOAWAY) f->code = rd32(f->payload + 4);
        if (h.type == MARCH_H2_WINDOW_UPDATE) f->inc = rd32(f->payload) & 0x7fffffff;
        if (h.type == MARCH_H2_HEADERS)
            CHECK(march_hpack_decode(&k->dec, f->payload, h.length, 0, 0, collect, f) == 0);
        off += 9 + h.length;
    }
    CHECK(off == len);
    march_h2_conn_consume_output(k->c, len);
}

static frame_t *find_frame(uint8_t type, uint32_t sid) {
    for (int i = 0; i < g_nframes; i++)
        if (g_frames[i].type == type && g_frames[i].sid == sid) return &g_frames[i];
    return NULL;
}

static const char *hval(const frame_t *f, const char *name) {
    for (int i = 0; f && i < f->nh; i++)
        if (strcmp(f->h[i].name, name) == 0) return f->h[i].value;
    return NULL;
}

static int feed(cli_t *k, march_hpack_buf_t *b) {
    int rc = march_h2_conn_feed(k->c, b->data, b->len);
    b->len = 0;
    return rc;
}

static march_h2_config_t cfg_default(void) {
    march_h2_config_t cfg;
    march_h2_config_default(&cfg, 1 << 20, 1);
    return cfg;
}

/* A connection past the preface and SETTINGS exchange; output drained. */
static void cli_open(cli_t *k, const march_h2_config_t *cfg, const march_h2_setting_t *s, size_t ns) {
    k->c = march_h2_conn_new(cfg);
    march_hpack_encoder_init(&k->enc);
    march_hpack_decoder_init(&k->dec, 4096);
    march_hpack_buf_t b = { 0 };
    march_hpack_buf_reserve(&b, 24);
    memcpy(b.data, MARCH_H2_PREFACE, 24);
    b.len = 24;
    march_h2_write_settings(&b, s, ns);
    CHECK(march_h2_conn_feed(k->c, b.data, b.len) == 0);
    march_hpack_buf_free(&b);
    CHECK(march_h2_conn_started(k->c));
    drain(k);
}

static void cli_close(cli_t *k) {
    march_h2_conn_free(k->c);
    march_hpack_encoder_free(&k->enc);
    march_hpack_decoder_free(&k->dec);
    for (int i = 0; i < g_nframes; i++) free(g_frames[i].payload);
    g_nframes = 0;
}

/* A header block from "name: value" pairs (NULL-terminated). */
static void block(cli_t *k, march_hpack_buf_t *out, const char *const *kv) {
    march_hpack_encode_begin(&k->enc, out);
    for (int i = 0; kv[i]; i += 2)
        march_hpack_encode_field(&k->enc, out, (const uint8_t *)kv[i], strlen(kv[i]),
                                 (const uint8_t *)kv[i + 1], strlen(kv[i + 1]), MARCH_HPACK_INDEX);
}

static void send_headers(cli_t *k, uint32_t sid, const char *const *kv, int end_stream) {
    march_hpack_buf_t blk = { 0 }, b = { 0 };
    block(k, &blk, kv);
    march_h2_write_headers(&b, sid, blk.data, blk.len, end_stream, 16384);
    feed(k, &b);
    march_hpack_buf_free(&blk);
    march_hpack_buf_free(&b);
}

static void send_data(cli_t *k, uint32_t sid, const char *d, size_t n, int end_stream) {
    march_hpack_buf_t b = { 0 };
    march_h2_write_data(&b, sid, (const uint8_t *)d, n, end_stream, 16384);
    feed(k, &b);
    march_hpack_buf_free(&b);
}

static const char *const GET_ROOT[] = {
    ":method", "GET", ":scheme", "https", ":path", "/hello?x=1", ":authority", "example.test",
    "user-agent", "t", NULL };

/* One GET on [sid] answered 200 "ok": the connection is still healthy. */
static void still_serves(cli_t *k, uint32_t sid) {
    send_headers(k, sid, GET_ROOT, 1);
    march_h2_request_t *r = march_h2_conn_next_request(k->c);
    CHECK(r && r->stream_id == sid);
    if (!r) return;
    CHECK(march_h2_conn_respond(k->c, sid, 200, NULL, 0, (const uint8_t *)"ok", 2, 0) == 0);
    march_h2_request_free(r);
    drain(k);
    frame_t *h = find_frame(MARCH_H2_HEADERS, sid), *d = find_frame(MARCH_H2_DATA, sid);
    CHECK(h && hval(h, ":status") && strcmp(hval(h, ":status"), "200") == 0);
    CHECK(d && d->len == 2 && memcmp(d->payload, "ok", 2) == 0 && (d->flags & MARCH_H2_FLAG_END_STREAM));
}

/* ── Cases ───────────────────────────────────────────────────────────── */

static void t_handshake(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    k.c = march_h2_conn_new(&cfg);
    march_hpack_encoder_init(&k.enc);
    march_hpack_decoder_init(&k.dec, 4096);
    drain(&k);
    /* Our SETTINGS first, then the connection window raised. */
    CHECK(g_nframes == 2 && g_frames[0].type == MARCH_H2_SETTINGS && g_frames[0].flags == 0);
    CHECK(g_frames[1].type == MARCH_H2_WINDOW_UPDATE && g_frames[1].sid == 0
          && g_frames[1].inc == (1u << 20) - 65535);
    march_hpack_buf_t b = { 0 };
    march_hpack_buf_reserve(&b, 24);
    memcpy(b.data, MARCH_H2_PREFACE, 24);
    b.len = 24;
    march_h2_write_settings(&b, NULL, 0);
    /* Byte by byte: the preface and frames may arrive in any pieces. */
    for (size_t i = 0; i < b.len; i++) CHECK(march_h2_conn_feed(k.c, b.data + i, 1) == 0);
    march_hpack_buf_free(&b);
    drain(&k);
    CHECK(g_nframes == 1 && g_frames[0].type == MARCH_H2_SETTINGS
          && g_frames[0].flags == MARCH_H2_FLAG_ACK);
    still_serves(&k, 1);
    cli_close(&k);
}

static void t_bad_preface(void) {
    march_h2_config_t cfg = cfg_default();
    march_h2_conn_t *c = march_h2_conn_new(&cfg);
    CHECK(march_h2_conn_feed(c, (const uint8_t *)"GET / HTTP/1.1\r\n", 16) == -1);
    CHECK(march_h2_conn_done(c));
    march_h2_conn_free(c);

    /* The first frame after the preface must be SETTINGS. */
    cli_t k;
    k.c = march_h2_conn_new(&cfg);
    march_hpack_encoder_init(&k.enc);
    march_hpack_decoder_init(&k.dec, 4096);
    drain(&k);
    march_hpack_buf_t b = { 0 };
    march_hpack_buf_reserve(&b, 24);
    memcpy(b.data, MARCH_H2_PREFACE, 24);
    b.len = 24;
    uint8_t op[8] = { 0 };
    march_h2_write_ping(&b, 0, op);
    CHECK(feed(&k, &b) == -1);
    march_hpack_buf_free(&b);
    drain(&k);
    frame_t *g = find_frame(MARCH_H2_GOAWAY, 0);
    CHECK(g && g->code == MARCH_H2_PROTOCOL_ERROR);
    cli_close(&k);
}

static void t_get(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    send_headers(&k, 1, GET_ROOT, 1);
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    CHECK(r != NULL);
    if (!r) { cli_close(&k); return; }
    CHECK(r->stream_id == 1 && r->method_len == 3 && memcmp(r->method, "GET", 3) == 0);
    CHECK(r->path_len == 10 && memcmp(r->path, "/hello?x=1", 10) == 0);
    CHECK(r->body_len == 0 && !r->head);
    /* :authority became the host field; the pseudo-headers are gone. */
    CHECK(r->nfields == 2 && r->fields[0].name_len == 4 && memcmp(r->fields[0].name, "host", 4) == 0
          && r->fields[0].value_len == 12 && memcmp(r->fields[0].value, "example.test", 12) == 0);
    CHECK(march_h2_conn_next_request(k.c) == NULL);
    march_h2_field_t rf[] = {
        { "Content-Type", 12, "text/plain", 10 },
        { "Connection", 10, "keep-alive", 10 },        /* dropped */
        { "Content-Length", 14, "999", 3 },            /* replaced */
    };
    CHECK(march_h2_conn_respond(k.c, 1, 201, rf, 3, (const uint8_t *)"hello", 5, 0) == 0);
    march_h2_request_free(r);
    drain(&k);
    frame_t *h = find_frame(MARCH_H2_HEADERS, 1), *d = find_frame(MARCH_H2_DATA, 1);
    CHECK(h && !(h->flags & MARCH_H2_FLAG_END_STREAM) && (h->flags & MARCH_H2_FLAG_END_HEADERS));
    CHECK(hval(h, ":status") && strcmp(hval(h, ":status"), "201") == 0);
    CHECK(hval(h, "content-type") && strcmp(hval(h, "content-type"), "text/plain") == 0);
    CHECK(hval(h, "content-length") && strcmp(hval(h, "content-length"), "5") == 0);
    CHECK(hval(h, "date") != NULL);
    CHECK(hval(h, "connection") == NULL && hval(h, "Content-Type") == NULL);
    CHECK(d && d->len == 5 && memcmp(d->payload, "hello", 5) == 0 && (d->flags & MARCH_H2_FLAG_END_STREAM));
    CHECK(march_h2_conn_open_streams(k.c) == 0);
    still_serves(&k, 3);
    cli_close(&k);
}

static void t_head_and_204(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    static const char *const head[] = { ":method", "HEAD", ":scheme", "https", ":path", "/", ":authority", "t.test", NULL };
    send_headers(&k, 1, head, 1);
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    CHECK(r && r->head);
    march_h2_field_t hcl[] = { { "Content-Length", 14, "3", 1 } };
    march_h2_conn_respond(k.c, 1, 200, hcl, 1, NULL, 0, 1);
    march_h2_request_free(r);
    drain(&k);
    frame_t *h = find_frame(MARCH_H2_HEADERS, 1);
    CHECK(h && (h->flags & MARCH_H2_FLAG_END_STREAM) && find_frame(MARCH_H2_DATA, 1) == NULL);
    CHECK(hval(h, "content-length") && strcmp(hval(h, "content-length"), "3") == 0);
    send_headers(&k, 3, GET_ROOT, 1);
    r = march_h2_conn_next_request(k.c);
    march_h2_conn_respond(k.c, 3, 204, NULL, 0, (const uint8_t *)"x", 1, 0);
    march_h2_request_free(r);
    drain(&k);
    h = find_frame(MARCH_H2_HEADERS, 3);
    CHECK(h && (h->flags & MARCH_H2_FLAG_END_STREAM) && hval(h, "content-length") == NULL);
    CHECK(find_frame(MARCH_H2_DATA, 3) == NULL);
    cli_close(&k);
}

static void t_post_body(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    static const char *const post[] = { ":method", "POST", ":scheme", "https", ":path", "/up", ":authority", "t.test",
                                        "content-length", "11", NULL };
    send_headers(&k, 1, post, 0);
    CHECK(march_h2_conn_next_request(k.c) == NULL);
    send_data(&k, 1, "hello ", 6, 0);
    send_data(&k, 1, "world", 5, 1);
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    CHECK(r && r->body_len == 11 && memcmp(r->body, "hello world", 11) == 0);
    march_h2_conn_respond(k.c, 1, 200, NULL, 0, NULL, 0, 0);
    march_h2_request_free(r);
    drain(&k);
    frame_t *h = find_frame(MARCH_H2_HEADERS, 1);
    CHECK(h && (h->flags & MARCH_H2_FLAG_END_STREAM));

    /* A body that does not match its content-length is malformed. */
    send_headers(&k, 3, post, 0);
    send_data(&k, 3, "short", 5, 1);
    CHECK(march_h2_conn_next_request(k.c) == NULL);
    drain(&k);
    frame_t *rst = find_frame(MARCH_H2_RST_STREAM, 3);
    CHECK(rst && rst->code == MARCH_H2_PROTOCOL_ERROR);

    /* Trailers are accepted and dropped. */
    static const char *const post2[] = { ":method", "POST", ":scheme", "https", ":path", "/t", ":authority", "t.test", NULL };
    static const char *const trailers[] = { "x-checksum", "abc", NULL };
    send_headers(&k, 5, post2, 0);
    send_data(&k, 5, "data", 4, 0);
    send_headers(&k, 5, trailers, 1);
    r = march_h2_conn_next_request(k.c);
    CHECK(r && r->body_len == 4 && r->nfields == 1);
    march_h2_conn_respond(k.c, 5, 200, NULL, 0, NULL, 0, 0);
    march_h2_request_free(r);
    drain(&k);
    still_serves(&k, 7);
    cli_close(&k);
}

/* Each block is a malformed request: a stream error, and the connection
 * (and its HPACK tables) carries on. */
static void t_malformed(void) {
    static const char *const cases[][16] = {
        { ":method", "GET", ":scheme", "https", ":path", "/", "Upper", "x", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", "connection", "close", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", "te", "gzip", NULL },
        { ":method", "GET", ":scheme", "https", "x-a", "b", ":path", "/", NULL },
        { ":method", "GET", ":scheme", "https", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "no-slash", NULL },
        { ":method", "GET", ":scheme", "ftp", ":path", "/", NULL },
        { ":method", "GET", ":method", "GET", ":scheme", "https", ":path", "/", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", ":status", "200", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", "x-v", " lead", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", "x-v", "a\r\nb: c", NULL },
        { ":method", "CONNECT", ":authority", "a:443", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", "transfer-encoding", "chunked", NULL },
    };
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    uint32_t sid = 1;
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++, sid += 2) {
        send_headers(&k, sid, cases[i], 1);
        CHECK(march_h2_conn_next_request(k.c) == NULL);
        drain(&k);
        frame_t *rst = find_frame(MARCH_H2_RST_STREAM, sid);
        if (!(rst && rst->code == MARCH_H2_PROTOCOL_ERROR))
            fprintf(stderr, "  malformed case %zu not reset\n", i);
        CHECK(rst && rst->code == MARCH_H2_PROTOCOL_ERROR);
        CHECK(find_frame(MARCH_H2_GOAWAY, 0) == NULL);
    }
    still_serves(&k, sid);
    cli_close(&k);
}

static void t_host_authority(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    static const char *const differ[] = { ":method", "GET", ":scheme", "https", ":path", "/",
                                          ":authority", "a.test", "host", "b.test", NULL };
    send_headers(&k, 1, differ, 1);
    CHECK(march_h2_conn_next_request(k.c) == NULL);
    drain(&k);
    frame_t *h = find_frame(MARCH_H2_HEADERS, 1);
    CHECK(h && hval(h, ":status") && strcmp(hval(h, ":status"), "400") == 0);
    /* Hosts HTTP/1.1 would refuse, or that say two things, are refused. */
    static const char *const hosts[][12] = {
        { ":method", "GET", ":scheme", "https", ":path", "/", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", "host", "a.test", "host", "b.test", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", "host", "a.test", "host", "a.test", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", ":authority", "", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", ":authority", "user@a.test", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", ":authority", "a.test/admin", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", ":authority", "a.test b", NULL },
        { ":method", "GET", ":scheme", "https", ":path", "/", "host", "a.test\tb", NULL },
    };
    for (uint32_t i = 0; i < sizeof hosts / sizeof hosts[0]; i++) {
        uint32_t sid = 101 + 2 * i;
        cli_t j;
        cli_open(&j, &cfg, NULL, 0);
        send_headers(&j, sid, hosts[i], 1);
        CHECK(march_h2_conn_next_request(j.c) == NULL);
        drain(&j);
        frame_t *a = find_frame(MARCH_H2_HEADERS, sid);
        CHECK(a && hval(a, ":status") && strcmp(hval(a, ":status"), "400") == 0);
        still_serves(&j, sid + 2);
        cli_close(&j);
    }
    static const char *const cookies[] = { ":method", "GET", ":scheme", "https", ":path", "/", ":authority", "t.test",
                                           "cookie", "a=1", "x-y", "z", "cookie", "b=2", NULL };
    send_headers(&k, 3, cookies, 1);
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    CHECK(r && r->nfields == 3);                   /* host first */
    if (r) {
        CHECK(r->fields[1].name_len == 6 && r->fields[1].value_len == 8
              && memcmp(r->fields[1].value, "a=1; b=2", 8) == 0);
        march_h2_conn_respond(k.c, 3, 200, NULL, 0, NULL, 0, 0);
        march_h2_request_free(r);
    }
    drain(&k);
    still_serves(&k, 5);
    cli_close(&k);
}

static void t_flow_control(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    march_h2_setting_t s[] = { { MARCH_H2_SETTINGS_INITIAL_WINDOW_SIZE, 10 } };
    cli_open(&k, &cfg, s, 1);
    send_headers(&k, 1, GET_ROOT, 1);
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    char body[25];
    memset(body, 'b', sizeof body);
    march_h2_conn_respond(k.c, 1, 200, NULL, 0, (const uint8_t *)body, sizeof body, 0);
    march_h2_request_free(r);
    drain(&k);
    frame_t *d = find_frame(MARCH_H2_DATA, 1);
    CHECK(d && d->len == 10 && !(d->flags & MARCH_H2_FLAG_END_STREAM));
    CHECK(march_h2_conn_open_streams(k.c) == 1);
    march_hpack_buf_t b = { 0 };
    march_h2_write_window_update(&b, 1, 5);
    feed(&k, &b);
    drain(&k);
    d = find_frame(MARCH_H2_DATA, 1);
    CHECK(d && d->len == 5);
    /* Raising SETTINGS_INITIAL_WINDOW_SIZE moves every open stream's window. */
    march_h2_setting_t s2[] = { { MARCH_H2_SETTINGS_INITIAL_WINDOW_SIZE, 100 } };
    march_h2_write_settings(&b, s2, 1);
    feed(&k, &b);
    drain(&k);
    d = find_frame(MARCH_H2_DATA, 1);
    CHECK(d && d->len == 10 && (d->flags & MARCH_H2_FLAG_END_STREAM));
    CHECK(march_h2_conn_open_streams(k.c) == 0);
    /* A window pushed past 2^31-1 is a FLOW_CONTROL_ERROR. */
    march_h2_write_window_update(&b, 0, 0x7fffffff);
    CHECK(feed(&k, &b) == -1);
    drain(&k);
    frame_t *g = find_frame(MARCH_H2_GOAWAY, 0);
    CHECK(g && g->code == MARCH_H2_FLOW_CONTROL_ERROR);
    march_hpack_buf_free(&b);
    cli_close(&k);
}

static void t_reset_and_limits(void) {
    march_h2_config_t cfg = cfg_default();
    cfg.max_concurrent_streams = 2;
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    send_headers(&k, 1, GET_ROOT, 1);
    send_headers(&k, 3, GET_ROOT, 1);
    send_headers(&k, 5, GET_ROOT, 1);              /* over the limit */
    drain(&k);
    frame_t *rst = find_frame(MARCH_H2_RST_STREAM, 5);
    CHECK(rst && rst->code == MARCH_H2_REFUSED_STREAM);
    march_h2_request_t *r1 = march_h2_conn_next_request(k.c);
    march_h2_request_t *r3 = march_h2_conn_next_request(k.c);
    CHECK(r1 && r3 && r1->stream_id == 1 && r3->stream_id == 3);
    /* The client resets stream 1 while its handler runs: the answer is
     * dropped, and the slot is held until then. */
    march_hpack_buf_t b = { 0 };
    march_h2_write_rst_stream(&b, 1, MARCH_H2_CANCEL);
    feed(&k, &b);
    CHECK(march_h2_conn_open_streams(k.c) == 2);
    march_h2_conn_respond(k.c, 1, 200, NULL, 0, (const uint8_t *)"x", 1, 0);
    CHECK(march_h2_conn_open_streams(k.c) == 1);
    drain(&k);
    CHECK(g_nframes == 0);
    march_h2_conn_respond(k.c, 3, 200, NULL, 0, NULL, 0, 0);
    march_h2_request_free(r1);
    march_h2_request_free(r3);
    drain(&k);
    CHECK(find_frame(MARCH_H2_HEADERS, 3) != NULL);
    /* A request reset before it was taken never comes out. */
    send_headers(&k, 7, GET_ROOT, 1);
    march_h2_write_rst_stream(&b, 7, MARCH_H2_CANCEL);
    feed(&k, &b);
    CHECK(march_h2_conn_next_request(k.c) == NULL);
    CHECK(march_h2_conn_open_streams(k.c) == 0);
    still_serves(&k, 9);
    march_hpack_buf_free(&b);
    cli_close(&k);
}

static void t_stream_states(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    /* DATA after END_STREAM (half-closed remote): STREAM_CLOSED on the stream. */
    send_headers(&k, 1, GET_ROOT, 1);
    send_data(&k, 1, "x", 1, 1);
    drain(&k);
    frame_t *rst = find_frame(MARCH_H2_RST_STREAM, 1);
    CHECK(rst && rst->code == MARCH_H2_STREAM_CLOSED);
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    CHECK(r == NULL);                              /* reset before it was taken */
    /* WINDOW_UPDATE and RST_STREAM on a closed stream are ignored. */
    march_hpack_buf_t b = { 0 };
    march_h2_write_window_update(&b, 1, 10);
    march_h2_write_rst_stream(&b, 1, MARCH_H2_CANCEL);
    CHECK(feed(&k, &b) == 0);
    drain(&k);
    CHECK(g_nframes == 0);
    /* DATA on an idle stream is a connection error. */
    still_serves(&k, 3);
    send_data(&k, 9, "x", 1, 1);
    drain(&k);
    frame_t *g = find_frame(MARCH_H2_GOAWAY, 0);
    CHECK(g && g->code == MARCH_H2_PROTOCOL_ERROR);
    CHECK(march_h2_conn_done(k.c));
    march_hpack_buf_free(&b);
    cli_close(&k);

    /* A stream id going backwards, or an even one, is a connection error. */
    cli_open(&k, &cfg, NULL, 0);
    send_headers(&k, 2, GET_ROOT, 1);
    drain(&k);
    g = find_frame(MARCH_H2_GOAWAY, 0);
    CHECK(g && g->code == MARCH_H2_PROTOCOL_ERROR);
    cli_close(&k);

    /* HEADERS on a stream that is gone: STREAM_CLOSED for the connection. */
    cli_open(&k, &cfg, NULL, 0);
    still_serves(&k, 5);
    send_headers(&k, 5, GET_ROOT, 1);
    drain(&k);
    g = find_frame(MARCH_H2_GOAWAY, 0);
    CHECK(g && g->code == MARCH_H2_STREAM_CLOSED);
    cli_close(&k);
}

static void t_continuation(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    /* A block split over HEADERS + CONTINUATION frames. */
    march_hpack_buf_t blk = { 0 }, b = { 0 };
    block(&k, &blk, GET_ROOT);
    march_h2_write_headers(&b, 1, blk.data, blk.len, 1, 5);   /* 5-byte fragments */
    feed(&k, &b);
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    CHECK(r && r->stream_id == 1);
    march_h2_conn_respond(k.c, 1, 200, NULL, 0, NULL, 0, 0);
    march_h2_request_free(r);
    drain(&k);
    /* Interrupted by another frame: PROTOCOL_ERROR for the connection. */
    blk.len = 0;
    block(&k, &blk, GET_ROOT);
    march_h2_write_frame_header(&b, 2, MARCH_H2_HEADERS, MARCH_H2_FLAG_END_STREAM, 3);
    march_hpack_buf_reserve(&b, 2);
    memcpy(b.data + b.len, blk.data, 2);
    b.len += 2;
    uint8_t op[8] = { 0 };
    march_h2_write_ping(&b, 0, op);
    CHECK(feed(&k, &b) == -1);
    drain(&k);
    frame_t *g = find_frame(MARCH_H2_GOAWAY, 0);
    CHECK(g && g->code == MARCH_H2_PROTOCOL_ERROR);
    cli_close(&k);

    /* A CONTINUATION flood: over the frame cap, ENHANCE_YOUR_CALM. */
    cfg.max_continuations = 8;
    cli_open(&k, &cfg, NULL, 0);
    march_h2_write_frame_header(&b, 1, MARCH_H2_HEADERS, 0, 1);
    march_hpack_buf_reserve(&b, 1);
    b.data[b.len++] = 0x82;                        /* :method GET */
    for (int i = 0; i < 20; i++) {
        march_h2_write_frame_header(&b, 1, MARCH_H2_CONTINUATION, 0, 1);
        march_hpack_buf_reserve(&b, 1);
        b.data[b.len++] = 0x84;                    /* :path / */
    }
    CHECK(feed(&k, &b) == -1);
    drain(&k);
    g = find_frame(MARCH_H2_GOAWAY, 0);
    CHECK(g && g->code == MARCH_H2_ENHANCE_YOUR_CALM);
    march_hpack_buf_free(&blk);
    march_hpack_buf_free(&b);
    cli_close(&k);
}

static void t_header_limits(void) {
    march_h2_config_t cfg = cfg_default();
    cfg.max_header_fields = 6;                     /* GET_ROOT has 5 */
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    static const char *const many[] = { ":method", "GET", ":scheme", "https", ":path", "/", ":authority", "t.test",
        "a", "1", "b", "2", "c", "3", "d", "4", NULL };
    send_headers(&k, 1, many, 1);
    CHECK(march_h2_conn_next_request(k.c) == NULL);
    drain(&k);
    frame_t *h = find_frame(MARCH_H2_HEADERS, 1);
    CHECK(h && hval(h, ":status") && strcmp(hval(h, ":status"), "431") == 0);
    /* The table is still in step: the same fields, now indexed, decode. */
    still_serves(&k, 3);
    cli_close(&k);

    /* A request over max_request_bytes: 413, and the rest of it is cut. */
    cfg = cfg_default();
    cfg.max_request_bytes = 300;
    cli_open(&k, &cfg, NULL, 0);
    static const char *const post[] = { ":method", "POST", ":scheme", "https", ":path", "/", ":authority", "t.test", NULL };
    send_headers(&k, 1, post, 0);
    char big[400];
    memset(big, 'z', sizeof big);
    send_data(&k, 1, big, sizeof big, 0);
    drain(&k);
    h = find_frame(MARCH_H2_HEADERS, 1);
    CHECK(h && hval(h, ":status") && strcmp(hval(h, ":status"), "413") == 0);
    frame_t *rst = find_frame(MARCH_H2_RST_STREAM, 1);
    CHECK(rst && rst->code == MARCH_H2_NO_ERROR);
    CHECK(march_h2_conn_open_streams(k.c) == 0);
    cli_close(&k);
}

static void t_ping_goaway(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    march_hpack_buf_t b = { 0 };
    uint8_t op[8] = { 1, 2, 3, 4, 5, 6, 7, 8 };
    march_h2_write_ping(&b, 0, op);
    feed(&k, &b);
    drain(&k);
    frame_t *p = find_frame(MARCH_H2_PING, 0);
    CHECK(p && p->flags == MARCH_H2_FLAG_ACK && p->len == 8 && memcmp(p->payload, op, 8) == 0);
    /* Shutting down: GOAWAY names the last stream; open ones finish, new
     * ones are refused. */
    send_headers(&k, 1, GET_ROOT, 1);
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    march_h2_conn_shutdown(k.c, MARCH_H2_NO_ERROR);
    send_headers(&k, 3, GET_ROOT, 1);
    CHECK(march_h2_conn_next_request(k.c) == NULL);
    CHECK(!march_h2_conn_done(k.c));
    march_h2_conn_respond(k.c, 1, 200, NULL, 0, NULL, 0, 0);
    march_h2_request_free(r);
    CHECK(march_h2_conn_done(k.c));
    drain(&k);
    frame_t *g = find_frame(MARCH_H2_GOAWAY, 0);
    CHECK(g && g->code == MARCH_H2_NO_ERROR && rd32(g->payload) == 1);
    frame_t *rst = find_frame(MARCH_H2_RST_STREAM, 3);
    CHECK(rst && rst->code == MARCH_H2_REFUSED_STREAM);
    march_hpack_buf_free(&b);
    cli_close(&k);
}

static void t_bad_response_header(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    send_headers(&k, 1, GET_ROOT, 1);
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    march_h2_field_t bad[] = { { "x-evil", 6, "a\r\nset-cookie: s=1", 18 } };
    march_h2_conn_respond(k.c, 1, 200, bad, 1, (const uint8_t *)"body", 4, 0);
    march_h2_request_free(r);
    drain(&k);
    frame_t *h = find_frame(MARCH_H2_HEADERS, 1);
    CHECK(h && hval(h, ":status") && strcmp(hval(h, ":status"), "500") == 0);
    CHECK(hval(h, "x-evil") == NULL);
    still_serves(&k, 3);
    cli_close(&k);
}

/* Many streams interleaved, answered out of order. */
static void t_many_streams(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    march_h2_request_t *rs[100];
    for (int i = 0; i < 100; i++) send_headers(&k, (uint32_t)(2 * i + 1), GET_ROOT, 1);
    for (int i = 0; i < 100; i++) {
        rs[i] = march_h2_conn_next_request(k.c);
        CHECK(rs[i] && rs[i]->stream_id == (uint32_t)(2 * i + 1));
    }
    CHECK(march_h2_conn_open_streams(k.c) == 100);
    for (int i = 99; i >= 0; i--) {
        if (!rs[i]) continue;
        char body[16];
        int n = snprintf(body, sizeof body, "r%d", i);
        march_h2_conn_respond(k.c, rs[i]->stream_id, 200, NULL, 0, (const uint8_t *)body, (size_t)n, 0);
        march_h2_request_free(rs[i]);
    }
    CHECK(march_h2_conn_open_streams(k.c) == 0);
    drain(&k);
    int ok = 1;
    for (int i = 0; i < 100; i++) {
        frame_t *d = find_frame(MARCH_H2_DATA, (uint32_t)(2 * i + 1));
        char body[16];
        int n = snprintf(body, sizeof body, "r%d", i);
        if (!d || d->len != (size_t)n || memcmp(d->payload, body, (size_t)n) != 0) ok = 0;
    }
    CHECK(ok);
    cli_close(&k);
}

/* Streams come and go in any order, with ids that share an index bucket
 * (64 buckets of odd ids: 128 apart), and each answer reaches its own. */
static void t_stream_index(void) {
    enum { MAXS = 100 };
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    uint32_t live[MAXS], sid = 1, seed = 7;
    int n = 0, wrong = 0, answered = 0;
    for (int round = 0; round < 4000; round++) {
        seed = seed * 1103515245u + 12345u;
        uint32_t r = seed >> 16;
        if (n < MAXS && (n == 0 || r % 5 < 3)) {
            send_headers(&k, sid, GET_ROOT, 1);
            march_h2_request_t *q = march_h2_conn_next_request(k.c);
            if (!q || q->stream_id != sid) wrong++;
            march_h2_request_free(q);
            live[n++] = sid;
            sid += r % 7 == 0 ? 128 : 2;
        } else {
            int i = (int)(r % (uint32_t)n);
            uint32_t id = live[i];
            live[i] = live[--n];
            char body[16];
            int len = snprintf(body, sizeof body, "s%u", id);
            drain(&k);
            march_h2_conn_respond(k.c, id, 200, NULL, 0, (const uint8_t *)body, (size_t)len, 0);
            /* A second answer finds nothing. */
            march_h2_conn_respond(k.c, id, 500, NULL, 0, NULL, 0, 0);
            drain(&k);
            frame_t *d = find_frame(MARCH_H2_DATA, id);
            if (!d || d->len != (size_t)len || memcmp(d->payload, body, (size_t)len) != 0) wrong++;
            answered++;
        }
        if (march_h2_conn_open_streams(k.c) != (uint32_t)n) wrong++;
    }
    CHECK(wrong == 0);
    CHECK(answered > 1000);
    cli_close(&k);
}

/* Random bytes after the preface never crash the engine, and every failure
 * ends with a GOAWAY. */
/* Remembering header blocks must change nothing a client or a handler can
 * see.  Two connections get the same bytes and give the same answers, one
 * with reuse off; requests and output must match byte for byte, through
 * table insertions, evictions, size updates, malformed and oversized
 * blocks, and requests refused for want of a stream. */
static uint32_t g_seed;
static uint32_t rnd(uint32_t n) {
    g_seed = g_seed * 1103515245u + 12345u;
    return (g_seed >> 16) % n;
}

static int same_bytes(const char *a, size_t an, const char *b, size_t bn) {
    return an == bn && (an == 0 || memcmp(a, b, an) == 0);
}

static int same_request(const march_h2_request_t *a, const march_h2_request_t *b) {
    if (!a || !b) return a == b;
    if (a->stream_id != b->stream_id || a->head != b->head || a->nfields != b->nfields
        || !same_bytes(a->method, a->method_len, b->method, b->method_len)
        || !same_bytes(a->path, a->path_len, b->path, b->path_len)
        || !same_bytes((const char *)a->body, a->body_len, (const char *)b->body, b->body_len)) return 0;
    for (size_t i = 0; i < a->nfields; i++)
        if (!same_bytes(a->fields[i].name, a->fields[i].name_len, b->fields[i].name, b->fields[i].name_len)
            || !same_bytes(a->fields[i].value, a->fields[i].value_len, b->fields[i].value, b->fields[i].value_len))
            return 0;
    return 1;
}

static int same_output(march_h2_conn_t *a, march_h2_conn_t *b) {
    size_t an, bn;
    const uint8_t *ap = march_h2_conn_output(a, &an), *bp = march_h2_conn_output(b, &bn);
    int same = same_bytes((const char *)ap, an, (const char *)bp, bn);
    march_h2_conn_consume_output(a, an);
    march_h2_conn_consume_output(b, bn);
    return same;
}

static void t_reuse_is_invisible(void) {
    static char longpath[250];                          /* longer than a pooled request holds */
    memset(longpath, 'l', sizeof longpath - 1);
    longpath[0] = '/';
    const char *const paths[] = {
        "/", "/index.html", "/a", "/a?q=1", "/users/42", "/%7e~_", "/bad path", "nope", "",
        longpath,
        "/tab\there", "/\x7f" };
    static const char *const methods[] = { "GET", "GET", "GET", "HEAD", "POST" };
    static const char *const agents[] = { "t", "t", "t", "curl/8.0", "a much longer agent string (x; y)" };
    static const int hows[] = { MARCH_HPACK_NO_INDEX, MARCH_HPACK_NO_INDEX, MARCH_HPACK_NO_INDEX,
                                MARCH_HPACK_NEVER_INDEX, MARCH_HPACK_INDEX };
    static char big[1500];
    memset(big, 'b', sizeof big);
    int wrong = 0, shared = 0, served = 0, failed = 0;
    g_seed = 11;
    for (int round = 0; round < 60; round++) {
        march_h2_config_t cfg = cfg_default(), plain;
        cfg.max_header_list = 2000;
        cfg.max_concurrent_streams = 6;
        plain = cfg;
        plain.no_reuse = 1;
        march_h2_conn_t *a = march_h2_conn_new(&cfg), *b = march_h2_conn_new(&plain);
        march_hpack_encoder_t enc;
        march_hpack_encoder_init(&enc);
        march_hpack_buf_t f = { 0 }, blk = { 0 };
        march_hpack_buf_reserve(&f, 24);
        memcpy(f.data, MARCH_H2_PREFACE, 24);
        f.len = 24;
        march_h2_write_settings(&f, NULL, 0);
        const march_h2_head_t *last = NULL;
        uint32_t held[8], sid = 1;
        int nheld = 0;
        for (int step = 0; step < 250; step++) {
            if (round % 2 && rnd(40) == 0) {          /* the client resizes the table we encode with */
                march_h2_setting_t st = { MARCH_H2_SETTINGS_HEADER_TABLE_SIZE, rnd(3) * 150 };
                march_h2_write_settings(&f, &st, 1);
            }
            if (round % 2 && rnd(40) == 0) march_hpack_encoder_set_max(&enc, rnd(3) * 200);   /* and its own */
            blk.len = 0;
            march_hpack_encode_begin(&enc, &blk);
#define F(n, v, vl, how) march_hpack_encode_field(&enc, &blk, (const uint8_t *)(n), strlen(n), (const uint8_t *)(v), vl, how)
            const char *m = methods[rnd(5)], *p = paths[rnd(12)], *ua = agents[rnd(5)];
            if (rnd(3)) p = paths[rnd(6)];
            F(":method", m, strlen(m), MARCH_HPACK_INDEX);
            if (rnd(30)) F(":scheme", "https", 5, MARCH_HPACK_INDEX);
            if (rnd(30)) F(":path", p, strlen(p), hows[rnd(5)]);
            if (rnd(30) == 0) F(":path", "/twice", 6, MARCH_HPACK_NO_INDEX);
            F(":authority", "example.test", 12, MARCH_HPACK_INDEX);
            F("user-agent", ua, strlen(ua), MARCH_HPACK_INDEX);
            if (rnd(6) == 0) { F("cookie", "a=1", 3, MARCH_HPACK_NEVER_INDEX); F("cookie", "b=2", 3, MARCH_HPACK_NEVER_INDEX); }
            if (rnd(6) == 0) F("content-length", "0", 1, MARCH_HPACK_NO_INDEX);
            if (rnd(25) == 0) F("x-big", big, 1400 + rnd(100), MARCH_HPACK_NO_INDEX);
            if (rnd(40) == 0) F("Bad", "x", 1, MARCH_HPACK_NO_INDEX);
#undef F
            int whole = rnd(8) != 0;
            march_h2_write_headers(&f, sid, blk.data, blk.len, whole, 16384);
            if (!whole) march_h2_write_data(&f, sid, (const uint8_t *)"body", 4, 1, 16384);
            sid += 2;
            int ra = march_h2_conn_feed(a, f.data, f.len), rb = march_h2_conn_feed(b, f.data, f.len);
            f.len = 0;
            if (ra != rb) wrong++;
            for (;;) {
                march_h2_request_t *x = march_h2_conn_next_request(a), *y = march_h2_conn_next_request(b);
                if (!same_request(x, y)) wrong++;
                if (x) {
                    if (x->shared == last) shared++;
                    last = x->shared;
                    held[nheld++] = x->stream_id;
                    served++;
                }
                march_h2_request_free(x);
                march_h2_request_free(y);
                if (!x || !y) break;
            }
            while (nheld > 0 && (nheld > 5 || rnd(4))) {
                uint32_t id = held[--nheld];
                char etag[16], vary[4] = { 'v', (char)('0' + rnd(3)), 0 };
                snprintf(etag, sizeof etag, "\"%u\"", rnd(1000));
                march_h2_field_t h[] = {
                    { "Content-Type", 12, "text/plain", 10 },
                    { "ETag", 4, etag, strlen(etag) },
                    { "Date", 4, "Mon, 22 Dec 2025 10:00:00 GMT", 29 },
                    { "x-kind", 6, vary, 2 },
                    { "set-cookie", 10, "s=1", 3 },
                    { "x-bad", 5, "a\nb", rnd(30) ? 1u : 3u },
                    { "Location", 8, "/a\rb", rnd(30) ? 2u : 4u },
                    { "x-huge", 6, big, rnd(20) ? 5u : 1500u },
                };
                size_t n = 3 + rnd(6);
                int st = rnd(5) ? 200 : rnd(2) ? 204 : 404, head = rnd(8) == 0;
                march_h2_conn_respond(a, id, st, h, n, (const uint8_t *)"hello", 5, head);
                march_h2_conn_respond(b, id, st, h, n, (const uint8_t *)"hello", 5, head);
            }
            if (!same_output(a, b)) wrong++;
            if (ra != 0 || rb != 0) { failed++; break; }
        }
        march_h2_conn_free(a);
        march_h2_conn_free(b);
        march_hpack_encoder_free(&enc);
        march_hpack_buf_free(&f);
        march_hpack_buf_free(&blk);
    }
    CHECK(wrong == 0);
    CHECK(served > 3000);
    CHECK(shared > 200);               /* reuse did happen */
    CHECK(failed < 60);
    if (wrong || served <= 3000 || shared <= 200) fprintf(stderr, "wrong %d served %d shared %d failed %d\n", wrong, served, shared, failed);
}

/* Blocks the random run cannot produce. */
static void t_reuse_edges(void) {
    march_h2_config_t cfg = cfg_default(), plain;
    cfg.max_header_list = 400;
    plain = cfg;
    plain.no_reuse = 1;
    march_h2_conn_t *a = march_h2_conn_new(&cfg), *b = march_h2_conn_new(&plain);
    march_hpack_buf_t f = { 0 }, blk = { 0 };
    march_hpack_buf_reserve(&f, 24);
    memcpy(f.data, MARCH_H2_PREFACE, 24);
    f.len = 24;
    march_h2_write_settings(&f, NULL, 0);
    march_hpack_encoder_t enc;
    march_hpack_encoder_init(&enc);
    static char fill[200], path[200];
    memset(fill, 'f', sizeof fill);
    memset(path, 'p', sizeof path);
    path[0] = '/';
    uint32_t sid = 1;
    int wrong = 0, got = 0;
    /* :method GET, :scheme https, :path /, :authority a, then: the same
     * insertion three times over, and the first and third of them by index. */
    static const uint8_t ins[]  = { 0x82, 0x87, 0x84, 0x01, 1, 'a', 0x40, 1, 'n', 1, 'v' };
    static const uint8_t use1[] = { 0x82, 0x87, 0x84, 0x01, 1, 'a', 0xbe };
    static const uint8_t use3[] = { 0x82, 0x87, 0x84, 0x01, 1, 'a', 0xc0 };
    for (int i = 0; i < 12; i++, sid += 2) {
        if (i < 3)       march_h2_write_headers(&f, sid, ins, sizeof ins, 1, 16384);
        else if (i == 3) march_h2_write_headers(&f, sid, use1, sizeof use1, 1, 16384);
        else if (i == 4) march_h2_write_headers(&f, sid, use3, sizeof use3, 1, 16384);
        else {
            /* The same block but for its path, which takes it over the limit
             * and back; the last ones huffman-coded. */
            blk.len = 0;
            march_hpack_encode_begin(&enc, &blk);
#define F(n, v, vl) march_hpack_encode_field(&enc, &blk, (const uint8_t *)(n), strlen(n), (const uint8_t *)(v), vl, MARCH_HPACK_NO_INDEX)
            F(":method", "GET", 3); F(":scheme", "https", 5);
            F(":path", path, i == 7 || i == 10 ? 150 : 2);
            F(":authority", "a", 1); F("x-f", fill, 100);
#undef F
            march_h2_write_headers(&f, sid, blk.data, blk.len, 1, 16384);
        }
        if (march_h2_conn_feed(a, f.data, f.len) != march_h2_conn_feed(b, f.data, f.len)) wrong++;
        f.len = 0;
        march_h2_request_t *x = march_h2_conn_next_request(a), *y = march_h2_conn_next_request(b);
        if (!same_request(x, y)) wrong++;
        if (y) got++;
        march_h2_request_free(x);
        march_h2_request_free(y);
        march_h2_conn_respond(a, sid, 200, NULL, 0, NULL, 0, 0);
        march_h2_conn_respond(b, sid, 200, NULL, 0, NULL, 0, 0);
        if (march_h2_conn_open_streams(a) != march_h2_conn_open_streams(b)) wrong++;
    }
    CHECK(wrong == 0);
    CHECK(got == 10);                                  /* two were over the limit */
    march_h2_conn_free(a);
    march_h2_conn_free(b);
    march_hpack_encoder_free(&enc);
    march_hpack_buf_free(&f);
    march_hpack_buf_free(&blk);
}

/* A kept head outlives its slot and the connection while a request has it,
 * and [user] is released once, when the last holder lets go. */
static int g_user_freed;
static void count_user_free(void *p) { (void)p; g_user_freed++; }

static void t_kept_head_lifetime(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    g_user_freed = 0;
    march_h2_request_t *r = NULL;
    for (uint32_t sid = 1; sid <= 5; sid += 2) {       /* the first ones fill the table */
        march_h2_request_free(r);
        send_headers(&k, sid, GET_ROOT, 1);
        r = march_h2_conn_next_request(k.c);
    }
    CHECK(r && r->shared->kept);
    if (!r) return;
    r->shared->user = &k;
    r->shared->user_free = count_user_free;
    send_headers(&k, 7, GET_ROOT, 1);
    march_h2_request_t *q = march_h2_conn_next_request(k.c);
    CHECK(q && q->shared == r->shared);
    march_h2_request_free(q);
    cli_close(&k);
    CHECK(g_user_freed == 0);
    CHECK(r->path_len == 10 && memcmp(r->path, "/hello?x=1", 10) == 0);
    CHECK(r->nfields == 2 && memcmp(r->fields[0].value, "example.test", 12) == 0);
    CHECK(!r->shared->kept);
    march_h2_request_free(r);
    CHECK(g_user_freed == 1);
}

/* A response larger than the windows: what went at once and what waited add
 * up to the body. */
static void t_partial_body(void) {
    march_h2_config_t cfg = cfg_default();
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    static uint8_t body[200000];
    for (size_t i = 0; i < sizeof body; i++) body[i] = (uint8_t)(i * 7 + i / 251);
    send_headers(&k, 1, GET_ROOT, 1);
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    CHECK(r != NULL);
    march_h2_request_free(r);
    uint8_t *mine = malloc(sizeof body);
    memcpy(mine, body, sizeof body);
    march_h2_conn_respond(k.c, 1, 200, NULL, 0, mine, sizeof body, 0);
    memset(mine, 0, sizeof body);                      /* the handler's body is gone */
    free(mine);
    size_t got = 0;
    int bad = 0, ended = 0;
    for (int i = 0; i < 20 && !ended; i++) {
        drain(&k);
        for (int j = 0; j < g_nframes; j++) {
            frame_t *d = &g_frames[j];
            if (d->type != MARCH_H2_DATA) continue;
            if (got + d->len > sizeof body || memcmp(d->payload, body + got, d->len) != 0) { bad = 1; break; }
            got += d->len;
            ended = d->flags & MARCH_H2_FLAG_END_STREAM;
        }
        march_hpack_buf_t b = { 0 };
        march_h2_write_window_update(&b, 0, 30000);
        march_h2_write_window_update(&b, 1, 30000);
        if (!ended) feed(&k, &b);
        march_hpack_buf_free(&b);
    }
    CHECK(!bad && ended && got == sizeof body);
    still_serves(&k, 3);
    cli_close(&k);
}

static void t_garbage(void) {
    march_h2_config_t cfg = cfg_default();
    unsigned seed = 12345;
    for (int round = 0; round < 2000; round++) {
        cli_t k;
        cli_open(&k, &cfg, NULL, 0);
        uint8_t buf[256];
        size_t n = 9 + (size_t)(rand_r(&seed) % 200);
        for (size_t i = 0; i < n; i++) buf[i] = (uint8_t)rand_r(&seed);
        int rc = march_h2_conn_feed(k.c, buf, n);
        drain(&k);
        if (rc == -1) CHECK(find_frame(MARCH_H2_GOAWAY, 0) != NULL);
        march_h2_request_t *r;
        while ((r = march_h2_conn_next_request(k.c))) {
            march_h2_conn_respond(k.c, r->stream_id, 200, NULL, 0, NULL, 0, 0);
            march_h2_request_free(r);
        }
        cli_close(&k);
    }
}


/* ── Steps 6–7: the body budget, queued output, timers ───────────────── */

static int64_t g_now;
static int64_t fake_now(void) { return g_now; }

static void send_body(cli_t *k, uint32_t sid, size_t n, int end_stream) {
    char *d = malloc(n);
    memset(d, 'p', n);
    send_data(k, sid, d, n, end_stream);
    free(d);
}

static const char *const POST_UP[] = { ":method", "POST", ":scheme", "https", ":path", "/up", ":authority", "t.test", NULL };

/* The connection receive window is the body budget: credit for a body
 * comes back when its stream is answered, not as the bytes arrive. */
static void t_body_budget(void) {
    march_h2_config_t cfg;
    march_h2_config_default(&cfg, 100000, 1);
    CHECK(cfg.connection_window == 100000);
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    send_headers(&k, 1, POST_UP, 0);
    send_body(&k, 1, 60000, 1);
    drain(&k);
    CHECK(find_frame(MARCH_H2_WINDOW_UPDATE, 0) == NULL);   /* held, not acked */
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    CHECK(r && r->body_len == 60000);
    march_h2_request_free(r);                               /* the Conn has it now */
    drain(&k);
    CHECK(find_frame(MARCH_H2_WINDOW_UPDATE, 0) == NULL);
    march_h2_conn_respond(k.c, 1, 200, NULL, 0, NULL, 0, 0);
    drain(&k);
    frame_t *w = find_frame(MARCH_H2_WINDOW_UPDATE, 0);
    CHECK(w && w->inc == 60000);                            /* released: credit back */
    /* Two bodies held at once may not pass the budget. */
    send_headers(&k, 3, POST_UP, 0);
    send_body(&k, 3, 60000, 1);
    send_headers(&k, 5, POST_UP, 0);
    send_body(&k, 5, 30000, 0);
    CHECK(!march_h2_conn_done(k.c));
    send_body(&k, 5, 20000, 1);                             /* 110,000 > 100,000 */
    drain(&k);
    frame_t *g = find_frame(MARCH_H2_GOAWAY, 0);
    CHECK(g && g->code == MARCH_H2_FLOW_CONTROL_ERROR);
    cli_close(&k);
    /* A stream the server dropped gives its bytes back at once. */
    cli_open(&k, &cfg, NULL, 0);
    send_headers(&k, 1, POST_UP, 0);
    march_hpack_buf_t b = { 0 };
    march_h2_write_rst_stream(&b, 1, MARCH_H2_CANCEL);
    feed(&k, &b);
    march_hpack_buf_free(&b);
    send_body(&k, 1, 60000, 0);                             /* in flight before the reset */
    drain(&k);
    w = find_frame(MARCH_H2_WINDOW_UPDATE, 0);
    CHECK(w && w->inc == 60000);
    still_serves(&k, 3);
    cli_close(&k);
}

/* Output waiting on the socket or on a window is counted, and the cap
 * says when to stop starting handlers. */
static void t_output_queue(void) {
    march_h2_config_t cfg = cfg_default();
    cfg.max_output = 1500;
    cli_t k;
    march_h2_setting_t s[] = { { MARCH_H2_SETTINGS_INITIAL_WINDOW_SIZE, 0 } };
    cli_open(&k, &cfg, s, 1);
    CHECK(march_h2_conn_queued(k.c) == 0);
    send_headers(&k, 1, GET_ROOT, 1);
    send_headers(&k, 3, GET_ROOT, 1);
    char body[1000];
    memset(body, 'q', sizeof body);
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    march_h2_conn_respond(k.c, 1, 200, NULL, 0, (const uint8_t *)body, sizeof body, 0);
    march_h2_request_free(r);
    CHECK(march_h2_conn_queued(k.c) > 1000);                /* headers out + body waiting */
    drain(&k);
    CHECK(march_h2_conn_queued(k.c) == 1000);
    CHECK(!march_h2_conn_output_full(k.c, 0));
    r = march_h2_conn_next_request(k.c);
    march_h2_conn_respond(k.c, 3, 200, NULL, 0, (const uint8_t *)body, sizeof body, 0);
    march_h2_request_free(r);
    drain(&k);
    CHECK(march_h2_conn_queued(k.c) == 2000);
    CHECK(march_h2_conn_output_full(k.c, 0));
    march_hpack_buf_t b = { 0 };
    march_h2_write_window_update(&b, 1, 1000);
    feed(&k, &b);
    CHECK(march_h2_conn_queued(k.c) > 1000);                /* moved to the socket buffer */
    drain(&k);
    CHECK(march_h2_conn_queued(k.c) == 1000);
    CHECK(!march_h2_conn_output_full(k.c, 0));
    march_h2_write_rst_stream(&b, 3, MARCH_H2_CANCEL);
    feed(&k, &b);
    CHECK(march_h2_conn_queued(k.c) == 0);                  /* a reset drops its body */
    march_hpack_buf_free(&b);
    cli_close(&k);
}

static march_h2_config_t cfg_timed(void) {
    march_h2_config_t cfg = cfg_default();
    cfg.now_ms = fake_now;
    cfg.header_ms = 5000;
    cfg.progress_ms = 10000;
    cfg.idle_ms = 20000;
    return cfg;
}

static void t_timers(void) {
    march_h2_config_t cfg = cfg_timed();
    cli_t k;
    /* The preface and first SETTINGS: the header timeout. */
    g_now = 1000;
    march_h2_conn_t *c = march_h2_conn_new(&cfg);
    CHECK(march_h2_conn_deadline(c) == 6000);
    g_now = 5999;
    CHECK(march_h2_conn_tick(c) == 0 && !march_h2_conn_done(c));
    g_now = 6000;
    CHECK(march_h2_conn_tick(c) == 0 && march_h2_conn_done(c));
    march_h2_conn_free(c);

    /* Idle: only while no stream is open; PING does not reset it. */
    g_now = 0;
    cli_open(&k, &cfg, NULL, 0);
    CHECK(march_h2_conn_deadline(k.c) == 20000);
    g_now = 15000;
    march_hpack_buf_t b = { 0 };
    march_h2_write_ping(&b, 0, (const uint8_t *)"12345678");
    feed(&k, &b);
    drain(&k);
    CHECK(march_h2_conn_deadline(k.c) == 20000);
    g_now = 20000;
    march_h2_conn_tick(k.c);
    drain(&k);
    frame_t *g = find_frame(MARCH_H2_GOAWAY, 0);
    CHECK(g && g->code == MARCH_H2_NO_ERROR && march_h2_conn_done(k.c));
    cli_close(&k);

    /* A request body: the progress timeout, per stream, reset by DATA;
     * expiry resets that stream and nothing else. */
    g_now = 0;
    cli_open(&k, &cfg, NULL, 0);
    send_headers(&k, 1, POST_UP, 0);
    CHECK(march_h2_conn_deadline(k.c) == 10000);
    g_now = 6000;
    send_body(&k, 1, 10, 0);
    drain(&k);
    CHECK(march_h2_conn_deadline(k.c) == 16000);
    g_now = 16000;
    CHECK(march_h2_conn_tick(k.c) == 0);
    drain(&k);
    frame_t *rst = find_frame(MARCH_H2_RST_STREAM, 1);
    CHECK(rst && rst->code == MARCH_H2_CANCEL);
    CHECK(!march_h2_conn_done(k.c) && march_h2_conn_open_streams(k.c) == 0);
    CHECK(march_h2_conn_deadline(k.c) == 36000);            /* idle again, from now */
    /* A stream with its handler: untimed. */
    send_headers(&k, 3, GET_ROOT, 1);
    march_h2_request_t *r = march_h2_conn_next_request(k.c);
    CHECK(march_h2_conn_deadline(k.c) == 0);
    /* Its answer stuck behind a zero window: send progress. */
    march_h2_setting_t s0[] = { { MARCH_H2_SETTINGS_INITIAL_WINDOW_SIZE, 0 } };
    march_h2_write_settings(&b, s0, 1);
    feed(&k, &b);
    march_h2_conn_respond(k.c, 3, 200, NULL, 0, (const uint8_t *)"stuck", 5, 0);
    march_h2_request_free(r);
    g_now = 17000;
    drain(&k);                                              /* bytes left: progress */
    CHECK(march_h2_conn_deadline(k.c) == 27000);
    g_now = 27000;
    CHECK(march_h2_conn_tick(k.c) == 1);                    /* close now */
    march_hpack_buf_free(&b);
    cli_close(&k);

    /* A header block left open: the header timeout ends the connection. */
    g_now = 0;
    cli_open(&k, &cfg, NULL, 0);
    march_hpack_buf_t blk = { 0 };
    block(&k, &blk, GET_ROOT);
    march_hpack_buf_t f = { 0 };
    march_h2_write_frame_header(&f, (uint32_t)blk.len, MARCH_H2_HEADERS,
                                MARCH_H2_FLAG_END_STREAM, 1);   /* no END_HEADERS */
    march_hpack_buf_reserve(&f, blk.len);
    memcpy(f.data + f.len, blk.data, blk.len);
    f.len += blk.len;
    g_now = 100;
    feed(&k, &f);
    CHECK(march_h2_conn_deadline(k.c) == 5100);
    g_now = 5100;
    march_h2_conn_tick(k.c);
    CHECK(march_h2_conn_done(k.c));
    march_hpack_buf_free(&blk);
    march_hpack_buf_free(&f);
    cli_close(&k);
}

/* ── Step 9: floods ──────────────────────────────────────────────────── */

/* Send everything queued without decoding it; the GOAWAY's code, or -1. */
static int64_t flush_goaway(cli_t *k) {
    size_t len, off = 0;
    int64_t code = -1;
    const uint8_t *p = march_h2_conn_output(k->c, &len);
    while (off + 9 <= len) {
        march_h2_frame_header_t h;
        march_h2_read_frame_header(p + off, &h);
        if (h.type == MARCH_H2_GOAWAY) code = rd32(p + off + 9 + 4);
        off += 9 + h.length;
    }
    CHECK(off == len);
    march_h2_conn_consume_output(k->c, len);
    return code;
}

enum { FL_RESET, FL_MADE_RESET, FL_PRIORITY, FL_SETTINGS, FL_EMPTY_DATA, FL_EMPTY_CONT,
       FL_EMPTY_UNKNOWN, FL_TINY_UPDATE, FL_PING_UNREAD, FL_BAD_HOST_UNREAD, FL_N };

/* One round of attack [a]; round [i] counts from 0. */
static void flood_round(cli_t *k, int a, uint32_t i, march_hpack_buf_t *b) {
    static const char *const nohost[] = { ":method", "GET", ":scheme", "https", ":path", "/", NULL };
    uint32_t sid = 2 * i + 3;
    uint8_t zero[8] = { 0 };
    march_hpack_buf_t blk = { 0 };
    switch (a) {
    case FL_RESET:                       /* CVE-2023-44487 */
        send_headers(k, sid, GET_ROOT, 1);
        march_h2_write_rst_stream(b, sid, MARCH_H2_CANCEL);
        break;
    case FL_MADE_RESET:                  /* CVE-2025-8671: we are made to reset it */
        send_headers(k, sid, GET_ROOT, 1);
        march_h2_write_window_update(b, sid, 0x7fffffff);
        break;
    case FL_PRIORITY:                    /* CVE-2019-9513 */
        march_h2_write_frame_header(b, 5, MARCH_H2_PRIORITY, 0, 1);
        march_hpack_buf_reserve(b, 5);
        memcpy(b->data + b->len, zero, 5);
        b->len += 5;
        break;
    case FL_SETTINGS: march_h2_write_settings(b, NULL, 0); break;                /* CVE-2019-9515 */
    case FL_EMPTY_DATA: march_h2_write_frame_header(b, 0, MARCH_H2_DATA, 0, 1); break;  /* 9518 */
    case FL_EMPTY_CONT:
        block(k, &blk, GET_ROOT);
        march_h2_write_frame_header(b, (uint32_t)blk.len, MARCH_H2_HEADERS, MARCH_H2_FLAG_END_STREAM, sid);
        march_hpack_buf_reserve(b, blk.len);
        memcpy(b->data + b->len, blk.data, blk.len);
        b->len += blk.len;
        march_h2_write_frame_header(b, 0, MARCH_H2_CONTINUATION, 0, sid);
        march_h2_write_frame_header(b, 0, MARCH_H2_CONTINUATION, MARCH_H2_FLAG_END_HEADERS, sid);
        break;
    case FL_EMPTY_UNKNOWN: march_h2_write_frame_header(b, 0, 0x42, 0, 0); break;
    case FL_TINY_UPDATE: march_h2_write_window_update(b, 0, 1); break;           /* CVE-2019-9511 */
    case FL_PING_UNREAD: march_h2_write_ping(b, 0, zero); break;                 /* CVE-2019-9512 */
    case FL_BAD_HOST_UNREAD: send_headers(k, sid, nohost, 1); break;
    }
    if (b->len) feed(k, b);
    march_hpack_buf_free(&blk);
}

/* Each flood is cut at its limit, no earlier and no later; the same frames
 * spread out at a rate a real client could reach are not. */
static void t_floods(void) {
    for (int a = 0; a < FL_N; a++) {
        int unread = a == FL_PING_UNREAD || a == FL_BAD_HOST_UNREAD;
        march_h2_config_t cfg = cfg_default();
        cfg.now_ms = fake_now;
        /* Only this attack's limit is low, so nothing else can end it. */
        uint32_t *lim = a <= FL_MADE_RESET ? &cfg.max_resets : a == FL_PRIORITY ? &cfg.max_priority
                      : a == FL_SETTINGS ? &cfg.max_settings : a <= FL_EMPTY_UNKNOWN ? &cfg.max_empty
                      : a == FL_TINY_UPDATE ? &cfg.max_tiny_updates : &cfg.max_control_queued;
        *lim = 20;
        for (int spread = 0; spread < 2; spread++) {
            g_now = 1000;
            cli_t k;
            cli_open(&k, &cfg, NULL, 0);
            uint32_t base = a == FL_SETTINGS ? 1 : 0;       /* the handshake's own */
            send_headers(&k, 1, POST_UP, 0);                /* a stream to aim at */
            CHECK(flush_goaway(&k) == -1);
            march_hpack_buf_t b = { 0 };
            int64_t code = -1;
            uint32_t i = 0;
            for (; i < 200 && code < 0; i++) {
                flood_round(&k, a, i, &b);
                /* Handlers answer, so slots are not what stops it. */
                march_h2_request_t *r;
                while ((r = march_h2_conn_next_request(k.c))) {
                    march_h2_conn_respond(k.c, r->stream_id, 200, NULL, 0, NULL, 0, 0);
                    march_h2_request_free(r);
                }
                if (unread && !spread) {
                    if (march_h2_conn_done(k.c)) code = flush_goaway(&k);
                } else {
                    code = flush_goaway(&k);
                }
                if (spread) g_now += cfg.flood_window_ms / 20;
            }
            if ((spread && code != -1) || (!spread && !(code == MARCH_H2_ENHANCE_YOUR_CALM && i == 21 - base)))
                fprintf(stderr, "  flood %d spread %d: code %lld after %u\n", a, spread, (long long)code, i);
            if (spread) CHECK(code == -1 && i == 200);
            else CHECK(code == MARCH_H2_ENHANCE_YOUR_CALM && i == 21 - base);
            march_hpack_buf_free(&b);
            cli_close(&k);
        }
    }
}

/* Rapid reset: a request whose handler is running keeps its slot, so resets
 * never let more than max_concurrent_streams handlers run at once. */
static void t_reset_holds_slots(void) {
    march_h2_config_t cfg = cfg_default();
    cfg.max_concurrent_streams = 8;
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    int running = 0;
    march_hpack_buf_t b = { 0 };
    for (uint32_t i = 0; i < 300; i++) {
        uint32_t sid = 2 * i + 1;
        send_headers(&k, sid, GET_ROOT, 1);
        march_h2_request_t *r = march_h2_conn_next_request(k.c);
        if (r) { running++; march_h2_request_free(r); }
        if (i & 1) march_h2_write_rst_stream(&b, sid, MARCH_H2_CANCEL);
        else       march_h2_write_window_update(&b, sid, 0x7fffffff);
        feed(&k, &b);
        CHECK(march_h2_conn_open_streams(k.c) <= 8);
        flush_goaway(&k);
    }
    CHECK(running == 8);
    march_hpack_buf_free(&b);
    cli_close(&k);
}

/* A client that acknowledges every small response with tiny WINDOW_UPDATEs,
 * and one whose refused upload is still arriving, are not attacks. */
static void t_not_floods(void) {
    march_h2_config_t cfg = cfg_default();
    cfg.max_tiny_updates = 20;
    cfg.max_resets = 20;
    cli_t k;
    cli_open(&k, &cfg, NULL, 0);
    march_hpack_buf_t b = { 0 };
    for (uint32_t i = 0; i < 500; i++) {
        still_serves(&k, 2 * i + 1);
        march_h2_write_window_update(&b, 0, 2);
        march_h2_write_window_update(&b, 2 * i + 1, 2);
        CHECK(feed(&k, &b) == 0);
    }
    cli_close(&k);

    cfg.max_request_bytes = 1000;
    cli_open(&k, &cfg, NULL, 0);
    send_headers(&k, 1, POST_UP, 0);
    send_body(&k, 1, 2000, 0);                    /* 413, and the stream is cut */
    drain(&k);
    CHECK(find_frame(MARCH_H2_HEADERS, 1) && find_frame(MARCH_H2_RST_STREAM, 1));
    for (int i = 0; i < 100; i++) send_body(&k, 1, 2000, i == 99);
    drain(&k);
    CHECK(find_frame(MARCH_H2_RST_STREAM, 1) == NULL && find_frame(MARCH_H2_GOAWAY, 0) == NULL);
    still_serves(&k, 3);
    march_hpack_buf_free(&b);
    cli_close(&k);
}

int main(void) {
    t_handshake();
    t_bad_preface();
    t_get();
    t_head_and_204();
    t_post_body();
    t_malformed();
    t_host_authority();
    t_flow_control();
    t_reset_and_limits();
    t_stream_states();
    t_continuation();
    t_header_limits();
    t_ping_goaway();
    t_bad_response_header();
    t_many_streams();
    t_stream_index();
    t_reuse_is_invisible();
    t_reuse_edges();
    t_kept_head_lifetime();
    t_partial_body();
    t_garbage();
    t_body_budget();
    t_output_queue();
    t_timers();
    t_floods();
    t_reset_holds_slots();
    t_not_floods();
    if (g_failed) {
        fprintf(stderr, "%d of %d checks failed\n", g_failed, g_total);
        return 1;
    }
    printf("h2 conn: all %d checks passed\n", g_total);
    return 0;
}
