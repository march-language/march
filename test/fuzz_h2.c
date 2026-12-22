/* test/fuzz_h2.c — fuzz the HTTP/2 frame parser, HPACK and the connection
 * engine.  scripts/fuzz-h2.sh builds it with libFuzzer, ASAN and UBSan (the
 * nightly fuzz-h2 job); with -DFUZZ_H2_STANDALONE it has its own main, which
 * runs the files named on the command line, or a fixed number of seeded
 * random inputs (dune's runtest-h2-fuzz, any compiler).
 *
 * The first byte picks a target: the HPACK decoder, one frame, or the
 * engine.  For the engine the rest is a script (see engine()), so the fuzzer
 * spends its time past the preface and frame lengths rather than on
 * guessing them.  Besides memory errors it checks what must always hold:
 * streams within the limit, output that is whole valid frames, replies
 * within their cap, a GOAWAY when the engine fails, and an HPACK table in
 * step with the client's (a request encoded by a real encoder still decodes).
 */
#include "march_h2_conn.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MUST(c) do { if (!(c)) { fprintf(stderr, "fuzz_h2: %s:%d: %s\n", __FILE__, __LINE__, #c); abort(); } } while (0)

static size_t g_fields, g_bytes;
static int count_field(void *ud, const uint8_t *n, size_t nl, const uint8_t *v, size_t vl, int ni) {
    (void)ud; (void)ni;
    /* Touch every byte: ASAN checks the ranges. */
    volatile uint8_t x = 0;
    for (size_t i = 0; i < nl; i++) x ^= n[i];
    for (size_t i = 0; i < vl; i++) x ^= v[i];
    g_fields++; g_bytes += nl + vl + 32;
    return 0;
}

/* Several blocks through one decoder, under the server's limits. */
static void hpack(const uint8_t *p, size_t n) {
    march_hpack_decoder_t d;
    march_hpack_decoder_init(&d, 4096);
    while (n > 0) {
        size_t k = p[0];
        p++; n--;
        if (k > n) k = n;
        g_fields = g_bytes = 0;
        if (march_hpack_decode(&d, p, k, 2048, 16, count_field, NULL) < 0) break;
        MUST(g_fields <= 16 && g_bytes <= 2048);
        p += k; n -= k;
    }
    march_hpack_decoder_free(&d);
}

static void one_frame(const uint8_t *p, size_t n) {
    if (n < MARCH_H2_FRAME_HEADER_LEN) return;
    march_h2_frame_header_t h;
    march_h2_read_frame_header(p, &h);
    h.length = (uint32_t)(n - MARCH_H2_FRAME_HEADER_LEN);       /* what is really there */
    uint8_t *copy = malloc(h.length ? h.length : 1);            /* exact size, for ASAN */
    memcpy(copy, p + MARCH_H2_FRAME_HEADER_LEN, h.length);
    march_h2_frame_t f;
    uint32_t err = 0;
    int rc = march_h2_parse_frame(&h, copy, MARCH_H2_DEFAULT_MAX_FRAME_SIZE, &f, &err);
    if (rc == MARCH_H2_FRAME_OK) {
        if (h.type == MARCH_H2_DATA || h.type == MARCH_H2_HEADERS) count_field(NULL, f.payload, f.payload_len, NULL, 0, 0);
        if (h.type == MARCH_H2_SETTINGS)
            for (size_t i = 0; i < march_h2_settings_count(&f); i++) {
                uint16_t id; uint32_t v;
                march_h2_setting_at(&f, i, &id, &v);
            }
    }
    free(copy);
}

static int64_t g_now;
static int64_t fake_now(void) { return g_now; }

typedef struct { int goaway; uint32_t code; } seen_t;

/* Take the engine's output: whole frames, each one legal to a client. */
static void take_output(march_h2_conn_t *c, march_hpack_decoder_t *dec, seen_t *seen) {
    size_t len, off = 0;
    const uint8_t *p = march_h2_conn_output(c, &len);
    while (off < len) {
        MUST(len - off >= MARCH_H2_FRAME_HEADER_LEN);
        march_h2_frame_header_t h;
        march_h2_read_frame_header(p + off, &h);
        MUST(len - off - MARCH_H2_FRAME_HEADER_LEN >= h.length);
        march_h2_frame_t f;
        uint32_t err = 0;
        MUST(march_h2_parse_frame(&h, p + off + 9, 1u << 24, &f, &err) == MARCH_H2_FRAME_OK);
        if (h.type == MARCH_H2_HEADERS && (h.flags & MARCH_H2_FLAG_END_HEADERS))
            MUST(march_hpack_decode(dec, f.payload, f.payload_len, 0, 0, count_field, NULL) == 0);
        if (h.type == MARCH_H2_GOAWAY) {
            seen->goaway = 1;
            seen->code = (uint32_t)p[off + 13] << 24 | (uint32_t)p[off + 14] << 16 | (uint32_t)p[off + 15] << 8 | p[off + 16];
        }
        off += 9 + h.length;
    }
    march_h2_conn_consume_output(c, len);
}

/* The script: an opcode byte, then its operands.
 *   0 type flags sid len bytes…   a frame, its length made right
 *   1 len bytes…                  raw bytes
 *   2 flags sid pick              HEADERS from a real encoder (a valid block)
 *   3 size                        a handler answers the oldest request it holds
 *   4                             the socket takes everything queued
 *   5 t                           time passes, timers run
 *   6 n type flags sid            the same empty frame n times
 *   7 sid                         a handler resets a stream
 *   8                             shutdown */
static void engine(const uint8_t *p, size_t n) {
    march_h2_config_t cfg;
    march_h2_config_default(&cfg, 70000, 0);
    cfg.max_concurrent_streams = 8;
    cfg.initial_window = 1000;
    cfg.max_header_list = 2048;
    cfg.max_header_block = 4096;
    cfg.max_header_fields = 16;
    cfg.max_continuations = 4;
    cfg.max_output = 8192;
    cfg.header_ms = 500; cfg.progress_ms = 1000; cfg.idle_ms = 2000;
    cfg.max_resets = cfg.max_priority = cfg.max_settings = cfg.max_empty = 50;
    cfg.max_tiny_updates = cfg.max_control_queued = 50;
    cfg.now_ms = fake_now;
    g_now = 1;
    march_h2_conn_t *c = march_h2_conn_new(&cfg);
    if (!c) return;
    march_hpack_encoder_t enc;
    march_hpack_decoder_t dec;
    march_hpack_encoder_init(&enc);
    march_hpack_decoder_init(&dec, 4096);
    march_hpack_buf_t b = { 0 }, blk = { 0 };
    march_h2_request_t *held[16];
    int nheld = 0;
    int garbled = 0;    /* header bytes of the fuzzer's own went in: enc is out of step */
    seen_t seen = { 0 };
    static uint8_t body[256 * 64];
#define ARG() (n > 0 ? (n--, *p++) : 0)
    int raw_start = n > 0 && (p[0] & 0x80);
    if (!raw_start) {
        march_hpack_buf_reserve(&b, 24);
        memcpy(b.data, MARCH_H2_PREFACE, 24);
        b.len = 24;
        march_h2_write_settings(&b, NULL, 0);
        MUST(march_h2_conn_feed(c, b.data, b.len) == 0);
        MUST(march_h2_conn_started(c));
    }
    while (n > 0) {
        int op = (*p++ & 0x7f) % 9;
        n--;
        b.len = 0;
        switch (op) {
        case 0: {
            uint8_t type = ARG() % 12, flags = ARG();
            uint32_t sid = ARG();
            size_t k = ARG();
            if (k > n) k = n;
            march_h2_write_frame_header(&b, (uint32_t)k, type, flags, sid);
            if (march_hpack_buf_reserve(&b, k ? k : 1) != 0) break;
            memcpy(b.data + b.len, p, k);
            b.len += k; p += k; n -= k;
            if (type == MARCH_H2_HEADERS || type == MARCH_H2_CONTINUATION || type == MARCH_H2_PUSH_PROMISE)
                garbled = 1;
            march_h2_conn_feed(c, b.data, b.len);
            break;
        }
        case 1: {
            size_t k = ARG();
            if (k > n) k = n;
            garbled = 1;
            march_h2_conn_feed(c, p, k);
            p += k; n -= k;
            break;
        }
        case 2: {
            uint8_t flags = ARG();
            uint32_t sid = ARG();
            if (sid == 0) sid = 1;              /* the writer refuses 0; enc must not run ahead */
            uint8_t pick = ARG();
            char v[8];
            snprintf(v, sizeof v, "v%d", pick & 15);
            blk.len = 0;
            march_hpack_encode_begin(&enc, &blk);
#define F(a, s) march_hpack_encode_field(&enc, &blk, (const uint8_t *)(a), strlen(a), (const uint8_t *)(s), strlen(s), MARCH_HPACK_INDEX)
            F(":method", pick & 16 ? "POST" : "GET");
            F(":scheme", "http");
            F(":path", "/x");
            if (!(pick & 32)) F(":authority", "t");
            F("x-v", v);
            if (pick & 64) F("content-length", "5");
            if (pick & 128) { F("cookie", "a=1"); F("cookie", v); }
#undef F
            march_h2_write_headers(&b, sid, blk.data, blk.len, flags & 1, 16384);
            march_h2_conn_feed(c, b.data, b.len);
            break;
        }
        case 3: {
            size_t k = (size_t)ARG() * 64;
            if (nheld == 0) break;
            march_h2_request_t *r = held[0];
            memmove(held, held + 1, (size_t)--nheld * sizeof held[0]);
            march_h2_conn_respond(c, r->stream_id, 200, r->fields, r->nfields, body, k, r->head);
            march_h2_request_free(r);
            break;
        }
        case 4: take_output(c, &dec, &seen); break;
        case 5:
            g_now += (int64_t)ARG() * 10;
            (void)march_h2_conn_deadline(c);
            march_h2_conn_tick(c);
            break;
        case 6: {
            int k = ARG();
            uint8_t type = ARG() % 12, flags = ARG();
            uint32_t sid = ARG();
            if (type == MARCH_H2_HEADERS || type == MARCH_H2_CONTINUATION) garbled = 1;
            while (k-- > 0) {
                b.len = 0;
                march_h2_write_frame_header(&b, 0, type, flags, sid);
                march_h2_conn_feed(c, b.data, b.len);
            }
            break;
        }
        case 7: march_h2_conn_reset(c, ARG(), MARCH_H2_INTERNAL_ERROR); break;
        case 8: march_h2_conn_shutdown(c, MARCH_H2_NO_ERROR); break;
        }
        while (nheld < 16) {
            march_h2_request_t *r = march_h2_conn_next_request(c);
            if (!r) break;
            /* What reaches a handler is fit for an HTTP/1.1-shaped Conn. */
            int hosts = 0;
            for (size_t i = 0; i < r->nfields; i++) {
                const march_h2_field_t *f = &r->fields[i];
                MUST(f->name_len > 0 && f->name[0] != ':');
                MUST(!memchr(f->name, '\n', f->name_len) && !memchr(f->value, '\n', f->value_len));
                MUST(!memchr(f->name, '\r', f->name_len) && !memchr(f->value, '\r', f->value_len));
                hosts += f->name_len == 4 && memcmp(f->name, "host", 4) == 0;
            }
            MUST(hosts == 1);
            MUST(r->path_len > 0 && !memchr(r->path, ' ', r->path_len));
            MUST(r->body_len <= cfg.max_request_bytes);
            held[nheld++] = r;
        }
        MUST(march_h2_conn_open_streams(c) <= cfg.max_concurrent_streams);
    }
#undef ARG
    take_output(c, &dec, &seen);
    if (march_h2_conn_feed(c, NULL, 0) != 0) MUST(seen.goaway);
    else if (!garbled && !raw_start && !march_h2_conn_done(c)) {
        /* Still healthy: the shared header state must be too. */
        blk.len = b.len = 0;
        march_hpack_encode_begin(&enc, &blk);
        march_hpack_encode_field(&enc, &blk, (const uint8_t *)"x-v", 3, (const uint8_t *)"v1", 2, MARCH_HPACK_INDEX);
        march_h2_write_headers(&b, 0x7ffffff1, blk.data, blk.len, 1, 16384);
        march_h2_conn_feed(c, b.data, b.len);
        take_output(c, &dec, &seen);
        MUST(!seen.goaway || seen.code != MARCH_H2_COMPRESSION_ERROR);
    }
    for (int i = 0; i < nheld; i++) march_h2_request_free(held[i]);
    march_h2_conn_free(c);
    march_hpack_encoder_free(&enc);
    march_hpack_decoder_free(&dec);
    march_hpack_buf_free(&b);
    march_hpack_buf_free(&blk);
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size == 0) return 0;
    switch (data[0] % 4) {
    case 0:  hpack(data + 1, size - 1); break;
    case 1:  one_frame(data + 1, size - 1); break;
    default: engine(data + 1, size - 1); break;
    }
    return 0;
}

#ifdef FUZZ_H2_STANDALONE
int main(int argc, char **argv) {
    if (argc > 1) {
        for (int i = 1; i < argc; i++) {
            FILE *f = fopen(argv[i], "rb");
            if (!f) { perror(argv[i]); return 1; }
            static uint8_t buf[1 << 20];
            size_t n = fread(buf, 1, sizeof buf, f);
            fclose(f);
            LLVMFuzzerTestOneInput(buf, n);
            printf("%s: ok\n", argv[i]);
        }
        return 0;
    }
    uint32_t x = 2463534242u;                 /* xorshift32: the same run everywhere */
#define RND() (x ^= x << 13, x ^= x >> 17, x ^= x << 5, x)
    enum { RUNS = 60000 };
    for (int i = 0; i < RUNS; i++) {
        uint8_t buf[400];
        size_t n = 1 + RND() % sizeof buf;
        for (size_t k = 0; k < n; k++) {
            uint32_t r = RND() >> 8;
            buf[k] = (uint8_t)(r & 0x300 ? r % 12 : r);     /* mostly small: opcodes, stream ids */
        }
        LLVMFuzzerTestOneInput(buf, n);
    }
    printf("fuzz_h2: %d random inputs ok\n", RUNS);
    return 0;
}
#endif
