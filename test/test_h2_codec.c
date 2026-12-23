/* test/test_h2_codec.c — HPACK (RFC 7541) and HTTP/2 frame (RFC 9113) codec.
 *
 *   cc -std=gnu11 -Wall -Wextra -I../runtime -O2 -o test_h2_codec \
 *      test_h2_codec.c ../runtime/march_hpack.c ../runtime/march_h2_frame.c -lpthread
 *
 * The HPACK cases include every worked example of RFC 7541 Appendix C
 * (hpack_rfc7541_vectors.h, generated from the RFC text): each is decoded,
 * checked against the header list and the dynamic table the RFC shows, and
 * encoded again, byte for byte.  The rest pin the error rules a hostile peer
 * reaches for, and a seeded random section round-trips and mutates blocks.
 */

#include "march_hpack.h"
#include "march_hpack_tables.h"
#include "march_h2_frame.h"
#include "hpack_rfc7541_vectors.h"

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

#define CHECKF(cond, ...)                                                      \
    do {                                                                       \
        g_total++;                                                             \
        if (!(cond)) {                                                         \
            g_failed++;                                                        \
            fprintf(stderr, "FAIL [%s:%d] %s: ", __FILE__, __LINE__, #cond);   \
            fprintf(stderr, __VA_ARGS__);                                      \
            fputc('\n', stderr);                                               \
        }                                                                      \
    } while (0)

/* ── A header list collected from the decoder ────────────────────────── */

typedef struct {
    int    n;
    char  *names[64];
    char  *values[64];
    int    never[64];
    int    stop_after;     /* emit returns non-zero after this many; 0 = never */
} hlist_t;

static int collect(void *ud, const uint8_t *n, size_t nl, const uint8_t *v, size_t vl, int never) {
    hlist_t *h = ud;
    if (h->n < 64) {
        h->names[h->n] = strndup((const char *)n, nl);
        h->values[h->n] = strndup((const char *)v, vl);
        h->never[h->n] = never;
        h->n++;
    }
    return h->stop_after && h->n >= h->stop_after;
}

static void hlist_clear(hlist_t *h) {
    for (int i = 0; i < h->n; i++) { free(h->names[i]); free(h->values[i]); }
    memset(h, 0, sizeof *h);
}

static int bytes_eq(const uint8_t *a, size_t al, const void *b, size_t bl) {
    return al == bl && memcmp(a, b, al) == 0;
}

/* ── §5.1 integers (C.1) ─────────────────────────────────────────────── */

static void test_integers(void) {
    march_hpack_buf_t b = {0};
    CHECK(march_hpack_encode_int(&b, 0, 5, 10) == 0);
    CHECK(bytes_eq(b.data, b.len, "\x0a", 1));                    /* C.1.1 */
    b.len = 0;
    CHECK(march_hpack_encode_int(&b, 0, 5, 1337) == 0);
    CHECK(bytes_eq(b.data, b.len, "\x1f\x9a\x0a", 3));            /* C.1.2 */
    b.len = 0;
    CHECK(march_hpack_encode_int(&b, 0, 8, 42) == 0);
    CHECK(bytes_eq(b.data, b.len, "\x2a", 1));                    /* C.1.3 */

    /* Round trips at the edges of every prefix. */
    uint32_t vals[] = { 0, 1, 30, 31, 32, 126, 127, 128, 254, 255, 256, 16383, 16384,
                        0xffffff, 0x7ffffffe, 0x7fffffff };
    for (int prefix = 1; prefix <= 8; prefix++) {
        for (size_t i = 0; i < sizeof vals / sizeof vals[0]; i++) {
            b.len = 0;
            CHECK(march_hpack_encode_int(&b, 0, prefix, vals[i]) == 0);
            const uint8_t *p = b.data;
            uint32_t got = 0;
            CHECKF(march_hpack_decode_int(&p, b.data + b.len, prefix, &got) == 0 && got == vals[i]
                   && p == b.data + b.len, "prefix %d value %u", prefix, vals[i]);
        }
    }
    /* Past 2^31 - 1: refused. */
    {
        const uint8_t big[] = { 0x1f, 0xff, 0xff, 0xff, 0xff, 0x0f };
        const uint8_t *p = big; uint32_t v;
        CHECK(march_hpack_decode_int(&p, big + sizeof big, 5, &v) < 0);
    }
    /* Zero-valued continuation groups padding a small number: refused. */
    {
        const uint8_t pad[] = { 0x1f, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00 };
        const uint8_t *p = pad; uint32_t v;
        CHECK(march_hpack_decode_int(&p, pad + sizeof pad, 5, &v) < 0);
    }
    /* Truncated: the continuation bit is set on the last byte. */
    {
        const uint8_t cut[] = { 0x1f, 0x9a };
        const uint8_t *p = cut; uint32_t v;
        CHECK(march_hpack_decode_int(&p, cut + sizeof cut, 5, &v) < 0);
    }
    march_hpack_buf_free(&b);
}

/* ── §5.2 Huffman ─────────────────────────────────────────────────────── */

static void test_huffman(void) {
    march_hpack_buf_t b = {0};
    /* From C.4.1. */
    const char *s = "www.example.com";
    CHECK(march_hpack_huffman_encode(&b, (const uint8_t *)s, strlen(s)) == 0);
    CHECK(bytes_eq(b.data, b.len, "\xf1\xe3\xc2\xe5\xf2\x3a\x6b\xa0\xab\x90\xf4\xff", 12));
    CHECK(march_hpack_huffman_encoded_len((const uint8_t *)s, strlen(s)) == 12);
    uint8_t out[512];
    long n = march_hpack_huffman_decode(b.data, b.len, out, sizeof out);
    CHECK(n == (long)strlen(s) && memcmp(out, s, (size_t)n) == 0);

    /* Every byte value, alone and all together. */
    for (int c = 0; c < 256; c++) {
        uint8_t one = (uint8_t)c;
        b.len = 0;
        CHECK(march_hpack_huffman_encode(&b, &one, 1) == 0);
        n = march_hpack_huffman_decode(b.data, b.len, out, sizeof out);
        CHECKF(n == 1 && out[0] == one, "byte %d", c);
    }
    uint8_t all[256];
    for (int c = 0; c < 256; c++) all[c] = (uint8_t)c;
    b.len = 0;
    CHECK(march_hpack_huffman_encode(&b, all, 256) == 0);
    n = march_hpack_huffman_decode(b.data, b.len, out, sizeof out);
    CHECK(n == 256 && memcmp(out, all, 256) == 0);

    /* Empty. */
    CHECK(march_hpack_huffman_decode((const uint8_t *)"", 0, out, sizeof out) == 0);

    /* EOS (30 ones) inside a string: refused. */
    { const uint8_t eos[] = { 0xff, 0xff, 0xff, 0xff }; CHECK(march_hpack_huffman_decode(eos, 4, out, sizeof out) < 0); }
    /* "a" is 00011 (5 bits); padding of 3 ones is fine, 0xff more is 8+ bits. */
    { const uint8_t ok[] = { 0x1f };            CHECK(march_hpack_huffman_decode(ok, 1, out, sizeof out) == 1 && out[0] == 'a'); }
    { const uint8_t pad8[] = { 0x1f, 0xff };    CHECK(march_hpack_huffman_decode(pad8, 2, out, sizeof out) < 0); }
    /* Padding that is not all ones. */
    { const uint8_t zero[] = { 0x18 };          CHECK(march_hpack_huffman_decode(zero, 1, out, sizeof out) < 0); }
    /* Output capacity is respected. */
    b.len = 0;
    CHECK(march_hpack_huffman_encode(&b, all, 256) == 0);
    CHECK(march_hpack_huffman_decode(b.data, b.len, out, 255) < 0);
    march_hpack_buf_free(&b);
}

/* ── RFC 7541 Appendix C, decoded and re-encoded ─────────────────────── */

static void test_rfc_vectors(void) {
    march_hpack_decoder_t dec;
    march_hpack_encoder_t enc;
    int cur_group = -1;
    march_hpack_buf_t out = {0};
    for (int i = 0; i < HPACK_RFC_VECTOR_COUNT; i++) {
        const hpack_vector_t *v = &hpack_rfc_vectors[i];
        if (v->group == 0 || v->group != cur_group) {
            if (cur_group != -1) { march_hpack_decoder_free(&dec); march_hpack_encoder_free(&enc); }
            march_hpack_decoder_init(&dec, MARCH_HPACK_DEFAULT_TABLE_SIZE);
            dec.table.max_size = v->table_max;
            march_hpack_encoder_init(&enc);
            enc.table.max_size = v->table_max;
            cur_group = v->group;
        }
        /* Decode. */
        hlist_t h = {0};
        int rc = march_hpack_decode(&dec, (const uint8_t *)v->encoded, v->encoded_len, 0, 0, collect, &h);
        CHECKF(rc == MARCH_HPACK_OK, "%s decode rc %d", v->section, rc);
        CHECKF(h.n == v->n_headers, "%s: %d fields, want %d", v->section, h.n, v->n_headers);
        for (int k = 0; k < h.n && k < v->n_headers; k++) {
            CHECKF(strcmp(h.names[k], v->names[k]) == 0 && strcmp(h.values[k], v->values[k]) == 0,
                   "%s field %d: %s: %s", v->section, k, h.names[k], h.values[k]);
        }
        CHECKF(dec.table.count == (uint32_t)v->n_entries && dec.table.size == v->table_size,
               "%s decoder table %u entries/%zu bytes, want %d/%zu", v->section,
               dec.table.count, dec.table.size, v->n_entries, v->table_size);
        for (int k = 0; k < v->n_entries && k < (int)dec.table.count; k++) {
            const march_hpack_entry_t *e = &dec.table.ring[(dec.table.head + k) & (dec.table.cap - 1)];
            CHECKF(e->name_len + e->value_len + 32 == v->entry_sizes[k], "%s entry %d size", v->section, k);
        }
        hlist_clear(&h);

        /* Encode the same list and get the same bytes. */
        enc.huffman = v->huffman;
        int how = MARCH_HPACK_INDEX;
        if (strcmp(v->section, "C.2.2") == 0) how = MARCH_HPACK_NO_INDEX;
        if (strcmp(v->section, "C.2.3") == 0) how = MARCH_HPACK_NEVER_INDEX;
        out.len = 0;
        CHECK(march_hpack_encode_begin(&enc, &out) == MARCH_HPACK_OK);
        for (int k = 0; k < v->n_headers; k++) {
            CHECK(march_hpack_encode_field(&enc, &out, (const uint8_t *)v->names[k], strlen(v->names[k]),
                                           (const uint8_t *)v->values[k], strlen(v->values[k]), how)
                  == MARCH_HPACK_OK);
        }
        CHECKF(bytes_eq(out.data, out.len, v->encoded, v->encoded_len),
               "%s: encoder wrote %zu bytes, the RFC %zu", v->section, out.len, v->encoded_len);
        CHECKF(enc.table.count == (uint32_t)v->n_entries && enc.table.size == v->table_size,
               "%s encoder table", v->section);
    }
    if (cur_group != -1) { march_hpack_decoder_free(&dec); march_hpack_encoder_free(&enc); }
    march_hpack_buf_free(&out);

    /* C.2.3's field is marked never-indexed on the way out. */
    march_hpack_decoder_init(&dec, 4096);
    hlist_t h = {0};
    CHECK(march_hpack_decode(&dec, (const uint8_t *)"\x10\x08password\x06secret", 17, 0, 0, collect, &h)
          == MARCH_HPACK_OK);
    CHECK(h.n == 1 && h.never[0] == 1);
    hlist_clear(&h);
    march_hpack_decoder_free(&dec);
}

/* ── Decoder rules ───────────────────────────────────────────────────── */

static int decode_str(march_hpack_decoder_t *d, const char *bytes, size_t len, hlist_t *h) {
    return march_hpack_decode(d, (const uint8_t *)bytes, len, 0, 0, collect, h);
}

static void test_decoder_rules(void) {
    march_hpack_decoder_t d;
    hlist_t h = {0};

    /* Index 0 and an index past the tables. */
    march_hpack_decoder_init(&d, 4096);
    CHECK(decode_str(&d, "\x80", 1, &h) == MARCH_HPACK_ERR_COMPRESSION);
    CHECK(decode_str(&d, "\xbe", 1, &h) == MARCH_HPACK_ERR_COMPRESSION);   /* 62, empty table */
    CHECK(decode_str(&d, "\x40\x01" "a\x01" "b" "\xbe", 6, &h) == MARCH_HPACK_OK);  /* now 62 exists */
    CHECK(decode_str(&d, "\xbf", 1, &h) == MARCH_HPACK_ERR_COMPRESSION);   /* 63 does not */
    hlist_clear(&h);
    march_hpack_decoder_free(&d);

    /* A string longer than the block. */
    march_hpack_decoder_init(&d, 4096);
    CHECK(decode_str(&d, "\x40\x05" "ab", 4, &h) == MARCH_HPACK_ERR_COMPRESSION);
    /* A literal cut off before its value. */
    CHECK(decode_str(&d, "\x40\x01" "a", 3, &h) == MARCH_HPACK_ERR_COMPRESSION);
    hlist_clear(&h);
    march_hpack_decoder_free(&d);

    /* Size updates: only before the first field, never above our setting. */
    march_hpack_decoder_init(&d, 4096);
    CHECK(decode_str(&d, "\x82\x20", 2, &h) == MARCH_HPACK_ERR_COMPRESSION);
    march_hpack_decoder_free(&d);
    march_hpack_decoder_init(&d, 4096);
    CHECK(decode_str(&d, "\x3f\xe2\x1f", 3, &h) == MARCH_HPACK_ERR_COMPRESSION);  /* 4097 */
    march_hpack_decoder_free(&d);
    march_hpack_decoder_init(&d, 4096);
    CHECK(decode_str(&d, "\x20\x3f\xe1\x1f\x82", 5, &h) == MARCH_HPACK_OK);        /* 0 then 4096 */
    CHECK(d.table.max_size == 4096);
    hlist_clear(&h);
    march_hpack_decoder_free(&d);

    /* Lowering our setting: the next block must start with an update no
     * larger than it, and the update evicts. */
    march_hpack_decoder_init(&d, 4096);
    CHECK(decode_str(&d, "\x40\x01" "a\x01" "b", 5, &h) == MARCH_HPACK_OK);
    CHECK(d.table.count == 1);
    march_hpack_decoder_set_settings_max(&d, 0);
    CHECK(decode_str(&d, "\x82", 1, &h) == MARCH_HPACK_ERR_COMPRESSION);
    march_hpack_decoder_free(&d);
    march_hpack_decoder_init(&d, 4096);
    CHECK(decode_str(&d, "\x40\x01" "a\x01" "b", 5, &h) == MARCH_HPACK_OK);
    march_hpack_decoder_set_settings_max(&d, 0);
    CHECK(decode_str(&d, "\x20\x82", 2, &h) == MARCH_HPACK_OK);
    CHECK(d.table.count == 0 && d.table.size == 0);
    hlist_clear(&h);
    march_hpack_decoder_free(&d);

    /* An entry larger than the table empties it and is not added (§4.4). */
    march_hpack_decoder_init(&d, 4096);
    CHECK(decode_str(&d, "\x3f\x02" "\x40\x01" "a\x01" "b", 7, &h) == MARCH_HPACK_OK);  /* max 33 < 34 */
    CHECK(d.table.count == 0);
    hlist_clear(&h);
    march_hpack_decoder_free(&d);

    /* A literal whose indexed name lives in the entry its insertion evicts:
     * table max 70 holds one 66-byte entry ("aaa…": 32 + 2 + 32). */
    march_hpack_decoder_init(&d, 4096);
    {
        march_hpack_buf_t b = {0};
        march_hpack_encode_int(&b, 0x20, 5, 70);
        uint8_t lit[] = { 0x40, 0x02, 'n', 'n', 0x20 };
        march_hpack_buf_reserve(&b, sizeof lit + 32);
        memcpy(b.data + b.len, lit, sizeof lit); b.len += sizeof lit;
        memset(b.data + b.len, 'v', 32); b.len += 32;
        /* Same name by index 62, new value: inserting evicts entry 62. */
        uint8_t lit2[] = { 0x7e, 0x20 };
        march_hpack_buf_reserve(&b, sizeof lit2 + 32);
        memcpy(b.data + b.len, lit2, sizeof lit2); b.len += sizeof lit2;
        memset(b.data + b.len, 'w', 32); b.len += 32;
        CHECK(march_hpack_decode(&d, b.data, b.len, 0, 0, collect, &h) == MARCH_HPACK_OK);
        CHECK(h.n == 2 && strcmp(h.names[1], "nn") == 0 && h.values[1][0] == 'w');
        CHECK(d.table.count == 1);
        const march_hpack_entry_t *e = &d.table.ring[d.table.head];
        CHECK(e->name_len == 2 && memcmp(e->data, "nn", 2) == 0 && e->data[2] == 'w');
        march_hpack_buf_free(&b);
    }
    hlist_clear(&h);
    march_hpack_decoder_free(&d);

    /* Over the list limit: no more fields emitted, but the rest of the
     * block is still decoded and inserted, so the table stays in step. */
    march_hpack_decoder_init(&d, 4096);
    {
        const char blk[] = "\x40\x01" "a\x01" "1" "\x40\x01" "b\x01" "2" "\x40\x01" "c\x01" "3";
        CHECK(march_hpack_decode(&d, (const uint8_t *)blk, sizeof blk - 1, 0, 1, collect, &h)
              == MARCH_HPACK_OVER_LIMIT);
        CHECK(h.n == 1);
        CHECK(d.table.count == 3);
        hlist_clear(&h);
        /* Byte limit: each field counts 1 + 1 + 32 = 34. */
        march_hpack_decoder_free(&d);
        march_hpack_decoder_init(&d, 4096);
        CHECK(march_hpack_decode(&d, (const uint8_t *)blk, sizeof blk - 1, 68, 0, collect, &h)
              == MARCH_HPACK_OVER_LIMIT);
        CHECK(h.n == 2);
        CHECK(d.table.count == 3);
        /* The next block can use what the over-limit block inserted. */
        hlist_clear(&h);
        CHECK(decode_str(&d, "\xbe", 1, &h) == MARCH_HPACK_OK);
        CHECK(h.n == 1 && strcmp(h.names[0], "c") == 0);
    }
    hlist_clear(&h);
    march_hpack_decoder_free(&d);

    /* The callback can stop decoding. */
    march_hpack_decoder_init(&d, 4096);
    h.stop_after = 1;
    CHECK(decode_str(&d, "\x82\x84", 2, &h) == MARCH_HPACK_ERR_CALLBACK);
    hlist_clear(&h);
    march_hpack_decoder_free(&d);
}

/* ── Encoder ─────────────────────────────────────────────────────────── */

static void test_encoder(void) {
    march_hpack_encoder_t e;
    march_hpack_decoder_t d;
    march_hpack_buf_t b = {0};
    hlist_t h = {0};

    /* A size update is announced at the next block; a drop then a rise
     * sends the smallest first (§4.2). */
    march_hpack_encoder_init(&e);
    march_hpack_decoder_init(&d, 4096);
    march_hpack_encoder_set_max(&e, 100);
    march_hpack_encoder_set_max(&e, 8192);          /* capped at 4096 */
    CHECK(march_hpack_encode_begin(&e, &b) == MARCH_HPACK_OK);
    CHECK(march_hpack_encode_field(&e, &b, (const uint8_t *)":method", 7, (const uint8_t *)"GET", 3, 0) == 0);
    CHECK(b.len >= 2 && (b.data[0] & 0xe0) == 0x20);
    CHECK(march_hpack_decode(&d, b.data, b.len, 0, 0, collect, &h) == MARCH_HPACK_OK);
    CHECK(h.n == 1 && d.table.max_size == 4096);
    hlist_clear(&h);
    /* Nothing pending: no update. */
    b.len = 0;
    CHECK(march_hpack_encode_begin(&e, &b) == MARCH_HPACK_OK && b.len == 0);

    /* A long value is not indexed; a repeated field becomes one byte. */
    char big[600];
    memset(big, 'x', sizeof big);
    b.len = 0;
    CHECK(march_hpack_encode_field(&e, &b, (const uint8_t *)"x-big", 5, (const uint8_t *)big, sizeof big, 0) == 0);
    CHECK(e.table.count == 0);
    b.len = 0;
    CHECK(march_hpack_encode_field(&e, &b, (const uint8_t *)"content-type", 12, (const uint8_t *)"text/plain", 10, 0) == 0);
    CHECK(e.table.count == 1);
    b.len = 0;
    CHECK(march_hpack_encode_field(&e, &b, (const uint8_t *)"content-type", 12, (const uint8_t *)"text/plain", 10, 0) == 0);
    CHECK(b.len == 1 && b.data[0] == 0xbe);
    /* Never-indexed is honoured even for a field the table has. */
    b.len = 0;
    CHECK(march_hpack_encode_field(&e, &b, (const uint8_t *)"content-type", 12, (const uint8_t *)"text/plain", 10,
                                   MARCH_HPACK_NEVER_INDEX) == 0);
    CHECK(b.len > 1 && (b.data[0] & 0xf0) == 0x10);
    march_hpack_encoder_free(&e);
    march_hpack_decoder_free(&d);
    march_hpack_buf_free(&b);
}

/* ── Frames ──────────────────────────────────────────────────────────── */

static int parse_bytes(const uint8_t *frame, uint32_t max, march_h2_frame_t *f, uint32_t *err) {
    march_h2_frame_header_t h;
    march_h2_read_frame_header(frame, &h);
    return march_h2_parse_frame(&h, frame + 9, max, f, err);
}

static void test_frames(void) {
    march_hpack_buf_t b = {0};
    march_h2_frame_t f;
    uint32_t err;

    CHECK(strlen(MARCH_H2_PREFACE) == MARCH_H2_PREFACE_LEN);

    /* Header round trip; the reserved bit is dropped on read. */
    CHECK(march_h2_write_frame_header(&b, 0x123456, 0x7, 0xab, 0x7fffffff) == 0);
    b.data[5] |= 0x80;
    march_h2_frame_header_t h;
    march_h2_read_frame_header(b.data, &h);
    CHECK(h.length == 0x123456 && h.type == 7 && h.flags == 0xab && h.stream_id == 0x7fffffff);

    /* DATA: padding removed, the whole length counted for flow control. */
    {
        const uint8_t fr[] = { 0,0,8, 0, 0x09, 0,0,0,1, 2, 'h','e','l','l','o', 0,0 };
        CHECK(parse_bytes(fr, 16384, &f, &err) == MARCH_H2_FRAME_OK);
        CHECK(f.payload_len == 5 && memcmp(f.payload, "hello", 5) == 0 && f.flow_len == 8);
    }
    /* Padding as long as the payload: PROTOCOL_ERROR. */
    {
        const uint8_t fr[] = { 0,0,3, 0, 0x08, 0,0,0,1, 3, 0,0 };
        CHECK(parse_bytes(fr, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_PROTOCOL_ERROR);
    }
    /* Padding exactly filling the rest: an empty DATA frame, allowed. */
    {
        const uint8_t fr[] = { 0,0,3, 0, 0x08, 0,0,0,1, 2, 0,0 };
        CHECK(parse_bytes(fr, 16384, &f, &err) == MARCH_H2_FRAME_OK && f.payload_len == 0);
    }
    /* DATA on stream 0. */
    {
        const uint8_t fr[] = { 0,0,0, 0, 0, 0,0,0,0 };
        CHECK(parse_bytes(fr, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_PROTOCOL_ERROR);
    }
    /* HEADERS with PRIORITY and PADDED. */
    {
        const uint8_t fr[] = { 0,0,9, 1, 0x2c, 0,0,0,3, 1, 0x80,0,0,1, 15, 0x82, 0x84, 0 };
        CHECK(parse_bytes(fr, 16384, &f, &err) == MARCH_H2_FRAME_OK);
        CHECK(f.has_priority && f.exclusive && f.dependency == 1 && f.weight == 15);
        CHECK(f.payload_len == 2 && f.payload[0] == 0x82);
    }
    /* A stream depending on itself. */
    {
        const uint8_t fr[] = { 0,0,6, 1, 0x24, 0,0,0,3, 0,0,0,3, 15, 0x82 };
        CHECK(parse_bytes(fr, 16384, &f, &err) == MARCH_H2_FRAME_STREAM_ERROR && err == MARCH_H2_PROTOCOL_ERROR);
        const uint8_t pr[] = { 0,0,5, 2, 0, 0,0,0,5, 0,0,0,5, 1 };
        CHECK(parse_bytes(pr, 16384, &f, &err) == MARCH_H2_FRAME_STREAM_ERROR && err == MARCH_H2_PROTOCOL_ERROR);
    }
    /* PRIORITY of the wrong length: a stream error. */
    {
        const uint8_t pr[] = { 0,0,4, 2, 0, 0,0,0,5, 0,0,0,1 };
        CHECK(parse_bytes(pr, 16384, &f, &err) == MARCH_H2_FRAME_STREAM_ERROR && err == MARCH_H2_FRAME_SIZE_ERROR);
    }
    /* RST_STREAM. */
    {
        const uint8_t ok[] = { 0,0,4, 3, 0, 0,0,0,1, 0,0,0,8 };
        CHECK(parse_bytes(ok, 16384, &f, &err) == MARCH_H2_FRAME_OK && f.error_code == MARCH_H2_CANCEL);
        const uint8_t s0[] = { 0,0,4, 3, 0, 0,0,0,0, 0,0,0,8 };
        CHECK(parse_bytes(s0, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_PROTOCOL_ERROR);
        const uint8_t bad[] = { 0,0,3, 3, 0, 0,0,0,1, 0,0,8 };
        CHECK(parse_bytes(bad, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_FRAME_SIZE_ERROR);
    }
    /* SETTINGS. */
    {
        b.len = 0;
        march_h2_setting_t s[] = { { MARCH_H2_SETTINGS_MAX_CONCURRENT_STREAMS, 128 },
                                   { MARCH_H2_SETTINGS_INITIAL_WINDOW_SIZE, 1 << 20 } };
        CHECK(march_h2_write_settings(&b, s, 2) == 0);
        CHECK(parse_bytes(b.data, 16384, &f, &err) == MARCH_H2_FRAME_OK && march_h2_settings_count(&f) == 2);
        uint16_t id; uint32_t v;
        march_h2_setting_at(&f, 1, &id, &v);
        CHECK(id == MARCH_H2_SETTINGS_INITIAL_WINDOW_SIZE && v == (1u << 20));

        const uint8_t ack_body[] = { 0,0,6, 4, 1, 0,0,0,0, 0,3,0,0,0,1 };
        CHECK(parse_bytes(ack_body, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_FRAME_SIZE_ERROR);
        const uint8_t odd[] = { 0,0,5, 4, 0, 0,0,0,0, 0,3,0,0,0 };
        CHECK(parse_bytes(odd, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_FRAME_SIZE_ERROR);
        const uint8_t on_stream[] = { 0,0,0, 4, 0, 0,0,0,1 };
        CHECK(parse_bytes(on_stream, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_PROTOCOL_ERROR);
        const uint8_t push2[] = { 0,0,6, 4, 0, 0,0,0,0, 0,2,0,0,0,2 };
        CHECK(parse_bytes(push2, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_PROTOCOL_ERROR);
        const uint8_t win[] = { 0,0,6, 4, 0, 0,0,0,0, 0,4,0x80,0,0,0 };
        CHECK(parse_bytes(win, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_FLOW_CONTROL_ERROR);
        const uint8_t small[] = { 0,0,6, 4, 0, 0,0,0,0, 0,5,0,0,0x3f,0xff };
        CHECK(parse_bytes(small, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_PROTOCOL_ERROR);
        const uint8_t unknown[] = { 0,0,6, 4, 0, 0,0,0,0, 0x12,0x34,0xff,0xff,0xff,0xff };
        CHECK(parse_bytes(unknown, 16384, &f, &err) == MARCH_H2_FRAME_OK);
        b.len = 0;
        CHECK(march_h2_write_settings_ack(&b) == 0);
        CHECK(parse_bytes(b.data, 16384, &f, &err) == MARCH_H2_FRAME_OK && (f.hdr.flags & MARCH_H2_FLAG_ACK));
    }
    /* PING and GOAWAY. */
    {
        b.len = 0;
        CHECK(march_h2_write_ping(&b, 1, (const uint8_t *)"12345678") == 0);
        CHECK(parse_bytes(b.data, 16384, &f, &err) == MARCH_H2_FRAME_OK && memcmp(f.payload, "12345678", 8) == 0);
        const uint8_t short_ping[] = { 0,0,7, 6, 0, 0,0,0,0, 1,2,3,4,5,6,7 };
        CHECK(parse_bytes(short_ping, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_FRAME_SIZE_ERROR);
        b.len = 0;
        CHECK(march_h2_write_goaway(&b, 7, MARCH_H2_ENHANCE_YOUR_CALM, (const uint8_t *)"slow", 4) == 0);
        CHECK(parse_bytes(b.data, 16384, &f, &err) == MARCH_H2_FRAME_OK);
        CHECK(f.last_stream_id == 7 && f.error_code == MARCH_H2_ENHANCE_YOUR_CALM && f.payload_len == 4);
    }
    /* WINDOW_UPDATE: a zero increment is a stream error on a stream and a
     * connection error on the connection. */
    {
        const uint8_t z1[] = { 0,0,4, 8, 0, 0,0,0,1, 0,0,0,0 };
        CHECK(parse_bytes(z1, 16384, &f, &err) == MARCH_H2_FRAME_STREAM_ERROR && err == MARCH_H2_PROTOCOL_ERROR);
        const uint8_t z0[] = { 0,0,4, 8, 0, 0,0,0,0, 0,0,0,0 };
        CHECK(parse_bytes(z0, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_PROTOCOL_ERROR);
        b.len = 0;
        CHECK(march_h2_write_window_update(&b, 0, 1 << 24) == 0);
        CHECK(parse_bytes(b.data, 16384, &f, &err) == MARCH_H2_FRAME_OK && f.window_increment == (1u << 24));
        CHECK(march_h2_write_window_update(&b, 0, 0) < 0);
    }
    /* Too large for our SETTINGS_MAX_FRAME_SIZE. */
    {
        const uint8_t big_data[] = { 0,0x40,0x01, 0, 0, 0,0,0,1 };
        CHECK(parse_bytes(big_data, 16384, &f, &err) == MARCH_H2_FRAME_STREAM_ERROR && err == MARCH_H2_FRAME_SIZE_ERROR);
        const uint8_t big_headers[] = { 0,0x40,0x01, 1, 0, 0,0,0,1 };
        CHECK(parse_bytes(big_headers, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR && err == MARCH_H2_FRAME_SIZE_ERROR);
        const uint8_t big_cont[] = { 0,0x40,0x01, 9, 0, 0,0,0,1 };
        CHECK(parse_bytes(big_cont, 16384, &f, &err) == MARCH_H2_FRAME_CONN_ERROR);
    }
    /* Unknown types are ignored. */
    {
        const uint8_t fr[] = { 0,0,2, 0xfa, 0xff, 0,0,0,1, 1,2 };
        CHECK(parse_bytes(fr, 16384, &f, &err) == MARCH_H2_FRAME_IGNORE);
    }
    /* A header block split into HEADERS + CONTINUATIONs. */
    {
        uint8_t block[40000];
        for (size_t i = 0; i < sizeof block; i++) block[i] = (uint8_t)i;
        b.len = 0;
        CHECK(march_h2_write_headers(&b, 5, block, sizeof block, 1, 16384) == 0);
        size_t off = 0, got = 0; int frames = 0, ok = 1;
        while (off < b.len) {
            march_h2_read_frame_header(b.data + off, &h);
            int last = off + 9 + h.length == b.len;
            if (frames == 0) ok &= h.type == MARCH_H2_HEADERS && (h.flags & MARCH_H2_FLAG_END_STREAM);
            else ok &= h.type == MARCH_H2_CONTINUATION && !(h.flags & MARCH_H2_FLAG_END_STREAM);
            ok &= ((h.flags & MARCH_H2_FLAG_END_HEADERS) != 0) == last;
            ok &= h.stream_id == 5 && h.length <= 16384;
            ok &= memcmp(b.data + off + 9, block + got, h.length) == 0;
            got += h.length; off += 9 + h.length; frames++;
        }
        CHECK(ok && frames == 3 && got == sizeof block);
        /* A small block is one HEADERS with END_HEADERS. */
        b.len = 0;
        CHECK(march_h2_write_headers(&b, 1, block, 10, 0, 16384) == 0);
        march_h2_read_frame_header(b.data, &h);
        CHECK(b.len == 19 && h.flags == MARCH_H2_FLAG_END_HEADERS);
    }
    /* DATA split; an empty body with END_STREAM is one empty frame. */
    {
        uint8_t body[20000];
        memset(body, 'z', sizeof body);
        b.len = 0;
        CHECK(march_h2_write_data(&b, 3, body, sizeof body, 1, 16384) == 0);
        march_h2_read_frame_header(b.data, &h);
        CHECK(h.length == 16384 && h.flags == 0);
        march_h2_read_frame_header(b.data + 9 + 16384, &h);
        CHECK(h.length == 20000 - 16384 && h.flags == MARCH_H2_FLAG_END_STREAM);
        CHECK(b.len == 18 + sizeof body);
        b.len = 0;
        CHECK(march_h2_write_data(&b, 3, NULL, 0, 1, 16384) == 0);
        march_h2_read_frame_header(b.data, &h);
        CHECK(b.len == 9 && h.length == 0 && h.flags == MARCH_H2_FLAG_END_STREAM);
        CHECK(march_h2_write_data(&b, 0, body, 1, 1, 16384) < 0);
    }
    march_hpack_buf_free(&b);
}

/* ── Random round trips and mutations ────────────────────────────────── */

static uint64_t g_rng = 0x9e3779b97f4a7c15ull;
static uint32_t rnd(void) {
    g_rng ^= g_rng << 13; g_rng ^= g_rng >> 7; g_rng ^= g_rng << 17;
    return (uint32_t)(g_rng >> 11);
}

static const char *k_names[] = { ":method", ":path", ":status", "content-type", "x-a", "x-b",
                                  "cookie", "user-agent", "accept", "x-long-name-for-tests" };

static void test_random(void) {
    march_hpack_encoder_t e;
    march_hpack_decoder_t d;
    march_hpack_buf_t b = {0};
    march_hpack_encoder_init(&e);
    march_hpack_decoder_init(&d, 4096);
    int mismatches = 0;
    for (int round = 0; round < 3000; round++) {
        if (rnd() % 50 == 0) march_hpack_encoder_set_max(&e, rnd() % 5000);
        e.huffman = rnd() & 1;
        b.len = 0;
        CHECK(march_hpack_encode_begin(&e, &b) == 0);
        int n = 1 + (int)(rnd() % 12);
        char vals[12][80];
        int ni[12];
        for (int i = 0; i < n; i++) {
            ni[i] = (int)(rnd() % (sizeof k_names / sizeof k_names[0]));
            int vl = (int)(rnd() % 70);
            for (int k = 0; k < vl; k++) vals[i][k] = (char)(rnd() % 3 ? 'a' + rnd() % 26 : rnd() % 256);
            vals[i][vl] = 0;
            /* strlen semantics: a NUL cuts the value, which is fine. */
            march_hpack_encode_field(&e, &b, (const uint8_t *)k_names[ni[i]], strlen(k_names[ni[i]]),
                                     (const uint8_t *)vals[i], strlen(vals[i]), (int)(rnd() % 3));
        }
        hlist_t h = {0};
        int rc = march_hpack_decode(&d, b.data, b.len, 0, 0, collect, &h);
        int ok = rc == MARCH_HPACK_OK && h.n == n;
        for (int i = 0; ok && i < n; i++)
            ok = strcmp(h.names[i], k_names[ni[i]]) == 0 && strcmp(h.values[i], vals[i]) == 0;
        if (!ok) mismatches++;
        CHECK(d.table.count == e.table.count && d.table.size == e.table.size);
        hlist_clear(&h);
    }
    CHECKF(mismatches == 0, "%d of 3000 random blocks did not round-trip", mismatches);

    /* Mutated and random input: the decoder must return, never crash, and a
     * fresh decoder per block keeps one bad block from poisoning the rest. */
    for (int round = 0; round < 20000; round++) {
        march_hpack_decoder_t z;
        march_hpack_decoder_init(&z, 4096);
        uint8_t buf[256];
        size_t len = rnd() % sizeof buf;
        if (round % 2 && b.len) {
            len = b.len < sizeof buf ? b.len : sizeof buf;
            memcpy(buf, b.data, len);
            for (int k = 0; k < 3; k++) buf[rnd() % len] ^= (uint8_t)(1 << (rnd() % 8));
        } else {
            for (size_t k = 0; k < len; k++) buf[k] = (uint8_t)rnd();
        }
        hlist_t h = {0};
        int rc = march_hpack_decode(&z, buf, len, 1 << 16, 100, collect, &h);
        CHECK(rc == MARCH_HPACK_OK || rc == MARCH_HPACK_OVER_LIMIT || rc == MARCH_HPACK_ERR_COMPRESSION);
        CHECK(z.table.size <= z.table.max_size);
        hlist_clear(&h);
        march_hpack_decoder_free(&z);

        /* Frames: any header and payload parse without reading past it. */
        uint8_t fr[64];
        for (size_t k = 0; k < sizeof fr; k++) fr[k] = (uint8_t)rnd();
        march_h2_frame_header_t fh;
        march_h2_read_frame_header(fr, &fh);
        fh.length %= sizeof fr - 9 + 1;
        march_h2_frame_t f;
        uint32_t err;
        int frc = march_h2_parse_frame(&fh, fr + 9, 16384, &f, &err);
        CHECK(frc >= MARCH_H2_FRAME_OK && frc <= MARCH_H2_FRAME_CONN_ERROR);
        if (frc == MARCH_H2_FRAME_OK && f.payload_len)
            CHECK(f.payload >= fr + 9 && f.payload + f.payload_len <= fr + 9 + fh.length);
    }
    march_hpack_encoder_free(&e);
    march_hpack_decoder_free(&d);
    march_hpack_buf_free(&b);
}

/* What the encoder must find, by a plain scan of both tables: the first full
 * match and the first name match, static entries before dynamic ones. */
static void scan_tables(const march_hpack_table_t *t, const char *n, const char *v,
                        uint32_t *full, uint32_t *name) {
    *full = *name = 0;
    for (uint32_t i = 1; i <= MARCH_HPACK_STATIC_COUNT; i++) {
        if (strcmp(march_hpack_static[i].name, n) != 0) continue;
        if (!*name) *name = i;
        if (strcmp(march_hpack_static[i].value, v) == 0) { *full = i; return; }
    }
    for (uint32_t i = 0; i < t->count; i++) {
        const march_hpack_entry_t *d = &t->ring[(t->head + i) & (t->cap - 1)];
        if (d->name_len != strlen(n) || memcmp(d->data, n, d->name_len) != 0) continue;
        uint32_t idx = MARCH_HPACK_STATIC_COUNT + 1 + i;
        if (!*name) *name = idx;
        if (d->value_len == strlen(v) && memcmp(d->data + d->name_len, v, d->value_len) == 0) {
            *full = idx; return;
        }
    }
}

/* Every static name, and names that share a length, first, middle and last
 * byte with one another or with a static name, pick the scan's index. */
static void test_encoder_search(void) {
    static const char *const extra[] = {
        "x-abcde", "x-aacde", "x-abcfe", "dxte", "daxe", "etxg", "contont-type", "", "x",
    };
    static const char *const vals[] = { "", "GET", "200", "404", "/", "gzip, deflate", "a", "b", "c" };
    enum { NX = sizeof extra / sizeof *extra, NV = sizeof vals / sizeof *vals };
    march_hpack_encoder_t e;
    march_hpack_buf_t b = {0};
    march_hpack_encoder_init(&e);
    int wrong = 0, fulls = 0, dyn = 0;
    for (int round = 0; round < 20000; round++) {
        uint32_t k = rnd() % (MARCH_HPACK_STATIC_COUNT + 2 * NX);
        const char *n = k < MARCH_HPACK_STATIC_COUNT ? march_hpack_static[k + 1].name
                                                    : extra[(k - MARCH_HPACK_STATIC_COUNT) % NX];
        const char *v = rnd() % 4 == 0 && k < MARCH_HPACK_STATIC_COUNT ? march_hpack_static[k + 1].value
                                                                       : vals[rnd() % NV];
        uint32_t full, name, got = 0;
        scan_tables(&e.table, n, v, &full, &name);
        int add = rnd() % 2;
        b.len = 0;
        CHECK(march_hpack_encode_field(&e, &b, (const uint8_t *)n, strlen(n), (const uint8_t *)v, strlen(v),
                                       add ? MARCH_HPACK_INDEX : MARCH_HPACK_NO_INDEX) == 0);
        const uint8_t *p = b.data;
        int indexed = (b.data[0] & 0x80) != 0;
        CHECK(march_hpack_decode_int(&p, b.data + b.len, indexed ? 7 : add ? 6 : 4, &got) == 0);
        if (indexed != (full != 0) || got != (full ? full : name)) wrong++;
        fulls += full != 0;
        dyn += (full ? full : name) > MARCH_HPACK_STATIC_COUNT;
    }
    CHECKF(wrong == 0, "%d of 20000 fields used another index than a scan finds", wrong);
    CHECK(fulls > 1000 && dyn > 1000);      /* the rounds reached both tables */
    march_hpack_encoder_free(&e);
    march_hpack_buf_free(&b);
}

int main(void) {
    test_integers();
    test_huffman();
    test_rfc_vectors();
    test_decoder_rules();
    test_encoder();
    test_encoder_search();
    test_frames();
    test_random();
    printf("h2 codec: %d/%d checks passed\n", g_total - g_failed, g_total);
    return g_failed ? 1 : 0;
}
