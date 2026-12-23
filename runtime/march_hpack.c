/* runtime/march_hpack.c — HPACK (RFC 7541).  See march_hpack.h. */

#include "march_hpack.h"
#include "march_hpack_tables.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>

/* An integer past this is refused: no length, index or table size HTTP/2
 * needs comes near it, and it keeps every sum below in range. */
#define HPACK_INT_MAX 0x7fffffffu

/* ── Byte buffer ──────────────────────────────────────────────────────── */

void march_hpack_buf_free(march_hpack_buf_t *b) {
    free(b->data);
    b->data = NULL;
    b->len = b->cap = 0;
}

int march_hpack_buf_reserve(march_hpack_buf_t *b, size_t extra) {
    if (b->cap - b->len >= extra) return 0;
    size_t want = b->len + extra;
    if (want < b->len) return -1;                 /* overflow */
    size_t cap = b->cap ? b->cap : 256;
    while (cap < want) {
        if (cap > SIZE_MAX / 2) { cap = want; break; }
        cap *= 2;
    }
    uint8_t *p = realloc(b->data, cap);
    if (!p) return -1;
    b->data = p;
    b->cap = cap;
    return 0;
}

static int buf_put(march_hpack_buf_t *b, const void *src, size_t n) {
    if (march_hpack_buf_reserve(b, n) < 0) return -1;
    if (n) memcpy(b->data + b->len, src, n);
    b->len += n;
    return 0;
}

/* ── Integers (§5.1) ─────────────────────────────────────────────────── */

int march_hpack_decode_int(const uint8_t **pp, const uint8_t *end, int prefix_bits, uint32_t *out) {
    const uint8_t *p = *pp;
    if (p >= end) return -1;
    uint32_t mask = (1u << prefix_bits) - 1;
    uint32_t v = *p++ & mask;
    if (v < mask) { *pp = p; *out = v; return 0; }
    uint64_t acc = v;
    int shift = 0;
    for (;;) {
        if (p >= end) return -1;
        uint8_t b = *p++;
        acc += (uint64_t)(b & 0x7f) << shift;
        if (acc > HPACK_INT_MAX) return -1;
        if (!(b & 0x80)) break;
        shift += 7;
        /* Five continuation bytes already carry 35 bits: anything longer is
         * either over the limit or padded with zero groups, which only an
         * attacker sends. */
        if (shift > 28) return -1;
    }
    *pp = p;
    *out = (uint32_t)acc;
    return 0;
}

int march_hpack_encode_int(march_hpack_buf_t *out, uint8_t first, int prefix_bits, uint32_t v) {
    uint8_t tmp[6];
    size_t n = 0;
    uint32_t mask = (1u << prefix_bits) - 1;
    if (v < mask) {
        tmp[n++] = (uint8_t)(first | v);
    } else {
        tmp[n++] = (uint8_t)(first | mask);
        v -= mask;
        while (v >= 0x80) { tmp[n++] = (uint8_t)((v & 0x7f) | 0x80); v >>= 7; }
        tmp[n++] = (uint8_t)v;
    }
    return buf_put(out, tmp, n);
}

/* ── Huffman (§5.2, Appendix B) ──────────────────────────────────────── */

/* Canonical decoding tables, built once from the generated code: for each
 * length L, the first code of that length, how many codes have it, and
 * where its symbols start in march_hpack_huff_sorted. */
static uint32_t g_first[31];
static uint16_t g_count[31];
static uint16_t g_offset[31];
static pthread_once_t g_huff_once = PTHREAD_ONCE_INIT;

static void huff_init(void) {
    for (int i = 0; i < 257; i++) g_count[march_hpack_huff_len[i]]++;
    uint32_t code = 0;
    uint16_t off = 0;
    for (int len = 1; len <= 30; len++) {
        g_first[len] = code;
        g_offset[len] = off;
        code = (code + g_count[len]) << 1;
        off = (uint16_t)(off + g_count[len]);
    }
}

size_t march_hpack_huffman_encoded_len(const uint8_t *s, size_t len) {
    uint64_t bits = 0;
    for (size_t i = 0; i < len; i++) bits += march_hpack_huff_len[s[i]];
    return (size_t)((bits + 7) / 8);
}

int march_hpack_huffman_encode(march_hpack_buf_t *out, const uint8_t *s, size_t len) {
    size_t need = march_hpack_huffman_encoded_len(s, len);
    if (march_hpack_buf_reserve(out, need) < 0) return -1;
    uint8_t *dst = out->data + out->len;
    uint64_t acc = 0;
    int nbits = 0;
    for (size_t i = 0; i < len; i++) {
        acc = (acc << march_hpack_huff_len[s[i]]) | march_hpack_huff_code[s[i]];
        nbits += march_hpack_huff_len[s[i]];
        while (nbits >= 8) { nbits -= 8; *dst++ = (uint8_t)(acc >> nbits); }
    }
    if (nbits > 0)                                 /* pad with the EOS prefix: ones */
        *dst++ = (uint8_t)((acc << (8 - nbits)) | (0xffu >> nbits));
    out->len += need;
    return 0;
}

long march_hpack_huffman_decode(const uint8_t *in, size_t len, uint8_t *out, size_t out_cap) {
    pthread_once(&g_huff_once, huff_init);
    uint64_t acc = 0;      /* the low [nbits] bits are unread input */
    int nbits = 0;
    size_t i = 0, n = 0;
    for (;;) {
        while (nbits <= 56 && i < len) { acc = (acc << 8) | in[i++]; nbits += 8; }
        if (nbits == 0) break;
        /* At the end of the input, up to 7 one bits are padding (the most
         * significant bits of EOS).  No code is 7 or fewer ones, so such a
         * tail is never a symbol; any other short tail is decoded below and
         * fails if it is not a whole code. */
        if (i == len && nbits <= 7) {
            uint32_t rest = (uint32_t)(acc & ((1u << nbits) - 1));
            if (rest == (1u << nbits) - 1) break;
        }
        int found = -1, used = 0;
        int maxl = nbits < 30 ? nbits : 30;
        for (int l = 5; l <= maxl; l++) {
            uint32_t code = (uint32_t)(acc >> (nbits - l)) & ((1u << l) - 1);
            if (code - g_first[l] < g_count[l]) {
                found = march_hpack_huff_sorted[g_offset[l] + (code - g_first[l])];
                used = l;
                break;
            }
        }
        /* No code matched: the input ran out inside a code longer than 7
         * bits, which is not valid padding. */
        if (found < 0) return -1;
        if (found == 256) return -1;              /* EOS in a string (§5.2) */
        if (n >= out_cap) return -1;
        out[n++] = (uint8_t)found;
        nbits -= used;
    }
    return (long)n;
}

/* A digest of a name: its length and three of its bytes.  Equal names have
 * equal tags; unequal ones rarely do, so a search compares tags and reads
 * the name only on a match. */
static uint32_t name_tag(const uint8_t *name, size_t nlen) {
    if (!nlen) return 0;
    return ((uint32_t)nlen & 0xff) << 24 | (uint32_t)name[0] << 16
         | (uint32_t)name[nlen / 2] << 8 | name[nlen - 1];
}

/* ── Dynamic table (§2.3.2, §4) ──────────────────────────────────────── */

static void table_free(march_hpack_table_t *t) {
    for (uint32_t i = 0; i < t->count; i++) free(t->ring[(t->head + i) & (t->cap - 1)].data);
    free(t->ring);
    memset(t, 0, sizeof *t);
}

/* Entry [i], 0 = newest.  Caller checks i < count. */
static const march_hpack_entry_t *table_get(const march_hpack_table_t *t, uint32_t i) {
    return &t->ring[(t->head + i) & (t->cap - 1)];
}

static size_t entry_size(size_t nlen, size_t vlen) {
    return nlen + vlen + MARCH_HPACK_ENTRY_OVERHEAD;
}

static void table_evict_to(march_hpack_table_t *t, size_t limit) {
    while (t->size > limit && t->count > 0) {
        march_hpack_entry_t *e = &t->ring[(t->head + t->count - 1) & (t->cap - 1)];
        t->size -= entry_size(e->name_len, e->value_len);
        free(e->data);
        e->data = NULL;
        t->count--;
    }
}

static void table_set_max(march_hpack_table_t *t, size_t max) {
    t->gen++;
    t->max_size = max;
    table_evict_to(t, max);
}

/* §4.4: make room, then add.  An entry larger than the whole table empties
 * it and is not added, which is not an error. */
static int table_add(march_hpack_table_t *t, const uint8_t *name, size_t nlen,
                     const uint8_t *value, size_t vlen) {
    size_t sz = entry_size(nlen, vlen);
    t->gen++;
    if (sz > t->max_size) { table_evict_to(t, 0); return 0; }
    table_evict_to(t, t->max_size - sz);
    /* Eviction above frees entries, so [name] and [value] must not point
     * into this table: the decoder copies an indexed name first. */
    uint8_t *data = malloc(nlen + vlen ? nlen + vlen : 1);
    if (!data) return -1;
    if (nlen) memcpy(data, name, nlen);
    if (vlen) memcpy(data + nlen, value, vlen);
    if (t->count == t->cap) {
        uint32_t ncap = t->cap ? t->cap * 2 : 16;
        march_hpack_entry_t *nr = malloc(sizeof *nr * ncap);
        if (!nr) { free(data); return -1; }
        for (uint32_t i = 0; i < t->count; i++) nr[i] = *table_get(t, i);
        free(t->ring);
        t->ring = nr;
        t->cap = ncap;
        t->head = 0;
    }
    t->head = (t->head - 1) & (t->cap - 1);
    march_hpack_entry_t *e = &t->ring[t->head];
    e->data = data;
    e->name_len = (uint32_t)nlen;
    e->value_len = (uint32_t)vlen;
    e->name_tag = name_tag(name, nlen);
    t->count++;
    t->size += sz;
    return 0;
}

/* Look up HPACK index [idx] (1-based, static then dynamic). */
static int lookup(const march_hpack_table_t *t, uint32_t idx,
                  const uint8_t **name, size_t *nlen, const uint8_t **value, size_t *vlen) {
    if (idx == 0) return -1;
    if (idx <= MARCH_HPACK_STATIC_COUNT) {
        const march_hpack_static_entry_t *s = &march_hpack_static[idx];
        *name = (const uint8_t *)s->name;  *nlen = s->name_len;
        *value = (const uint8_t *)s->value; *vlen = s->value_len;
        return 0;
    }
    uint32_t d = idx - MARCH_HPACK_STATIC_COUNT - 1;
    if (d >= t->count) return -1;
    const march_hpack_entry_t *e = table_get(t, d);
    *name = e->data;                 *nlen = e->name_len;
    *value = e->data + e->name_len;  *vlen = e->value_len;
    return 0;
}

/* ── Decoder ─────────────────────────────────────────────────────────── */

void march_hpack_decoder_init(march_hpack_decoder_t *d, size_t settings_max) {
    memset(d, 0, sizeof *d);
    d->settings_max = settings_max;
    d->table.max_size = settings_max;
}

void march_hpack_decoder_free(march_hpack_decoder_t *d) {
    table_free(&d->table);
    free(d->scratch);
    memset(d, 0, sizeof *d);
}

void march_hpack_decoder_set_settings_max(march_hpack_decoder_t *d, size_t settings_max) {
    if (settings_max < d->table.max_size) d->update_required = 1;
    d->settings_max = settings_max;
}

static int scratch_reserve(march_hpack_decoder_t *d, size_t need) {
    if (d->scratch_cap >= need) return 0;
    size_t cap = d->scratch_cap ? d->scratch_cap : 256;
    while (cap < need) cap *= 2;
    uint8_t *p = realloc(d->scratch, cap);
    if (!p) return -1;
    d->scratch = p;
    d->scratch_cap = cap;
    return 0;
}

/* Read a string literal (§5.2) at *p.  Plain strings point into the input;
 * Huffman ones are decoded into scratch at offset *scratch_used. */
static int read_string(march_hpack_decoder_t *d, const uint8_t **pp, const uint8_t *end,
                       size_t *scratch_used, size_t *off_out, int *in_scratch,
                       const uint8_t **ptr_out, size_t *len_out) {
    const uint8_t *p = *pp;
    if (p >= end) return MARCH_HPACK_ERR_COMPRESSION;
    int huff = (*p & 0x80) != 0;
    uint32_t slen;
    if (march_hpack_decode_int(&p, end, 7, &slen) < 0) return MARCH_HPACK_ERR_COMPRESSION;
    if (slen > (size_t)(end - p)) return MARCH_HPACK_ERR_COMPRESSION;
    if (!huff) {
        *in_scratch = 0;
        *ptr_out = p;
        *len_out = slen;
    } else {
        /* The shortest code is 5 bits, so n bytes decode to at most 8n/5. */
        size_t max_out = ((size_t)slen * 8) / 5 + 1;
        if (scratch_reserve(d, *scratch_used + max_out) < 0) return MARCH_HPACK_ERR_NOMEM;
        long n = march_hpack_huffman_decode(p, slen, d->scratch + *scratch_used, max_out);
        if (n < 0) return MARCH_HPACK_ERR_COMPRESSION;
        *in_scratch = 1;
        *off_out = *scratch_used;
        *len_out = (size_t)n;
        *scratch_used += (size_t)n;
    }
    *pp = p + slen;
    return MARCH_HPACK_OK;
}

int march_hpack_decode(march_hpack_decoder_t *d, const uint8_t *in, size_t len,
                       size_t max_list_size, size_t max_fields,
                       march_hpack_emit_fn emit, void *ud) {
    const uint8_t *p = in, *end = len ? in + len : in;   /* an empty block may be NULL */
    int seen_field = 0, over = 0;
    size_t list_size = 0, fields = 0;
    /* Copy of an indexed name for a literal that is about to be inserted:
     * inserting may evict the entry the name lives in. */
    uint8_t *name_copy = NULL;
    size_t name_copy_cap = 0;
    int rc = MARCH_HPACK_OK;

    while (p < end) {
        uint8_t b = *p;
        if (b & 0x80) {                                    /* §6.1 indexed */
            uint32_t idx;
            const uint8_t *n, *v; size_t nl, vl;
            if (march_hpack_decode_int(&p, end, 7, &idx) < 0 ||
                lookup(&d->table, idx, &n, &nl, &v, &vl) < 0) { rc = MARCH_HPACK_ERR_COMPRESSION; goto out; }
            if (d->update_required) { rc = MARCH_HPACK_ERR_COMPRESSION; goto out; }
            seen_field = 1;
            list_size += entry_size(nl, vl);
            fields++;
            if (!over && ((max_list_size && list_size > max_list_size) || (max_fields && fields > max_fields))) over = 1;
            if (!over && emit && emit(ud, n, nl, v, vl, 0)) { rc = MARCH_HPACK_ERR_CALLBACK; goto out; }
            continue;
        }
        if ((b & 0xe0) == 0x20) {                          /* §6.3 size update */
            /* Only at the start of a block (RFC 7541 §4.2). */
            if (seen_field) { rc = MARCH_HPACK_ERR_COMPRESSION; goto out; }
            uint32_t sz;
            if (march_hpack_decode_int(&p, end, 5, &sz) < 0 || sz > d->settings_max) {
                rc = MARCH_HPACK_ERR_COMPRESSION; goto out;
            }
            table_set_max(&d->table, sz);
            d->update_required = 0;
            continue;
        }
        if (d->update_required) { rc = MARCH_HPACK_ERR_COMPRESSION; goto out; }
        int prefix, add, never;
        if ((b & 0xc0) == 0x40)      { prefix = 6; add = 1; never = 0; }   /* §6.2.1 */
        else if ((b & 0xf0) == 0x10) { prefix = 4; add = 0; never = 1; }   /* §6.2.3 */
        else                         { prefix = 4; add = 0; never = 0; }   /* §6.2.2 */
        uint32_t nidx;
        if (march_hpack_decode_int(&p, end, prefix, &nidx) < 0) { rc = MARCH_HPACK_ERR_COMPRESSION; goto out; }

        size_t scratch_used = 0;
        const uint8_t *n = NULL, *v = NULL; size_t nl = 0, vl = 0;
        size_t noff = 0, voff = 0; int nin = 0, vin = 0;
        if (nidx) {
            const uint8_t *iv; size_t ivl;
            if (lookup(&d->table, nidx, &n, &nl, &iv, &ivl) < 0) { rc = MARCH_HPACK_ERR_COMPRESSION; goto out; }
            if (add && nidx > MARCH_HPACK_STATIC_COUNT) {
                if (nl > name_copy_cap) {
                    uint8_t *c = realloc(name_copy, nl);
                    if (!c) { rc = MARCH_HPACK_ERR_NOMEM; goto out; }
                    name_copy = c; name_copy_cap = nl;
                }
                if (nl) memcpy(name_copy, n, nl);
                n = name_copy;
            }
        } else {
            rc = read_string(d, &p, end, &scratch_used, &noff, &nin, &n, &nl);
            if (rc != MARCH_HPACK_OK) goto out;
        }
        rc = read_string(d, &p, end, &scratch_used, &voff, &vin, &v, &vl);
        if (rc != MARCH_HPACK_OK) goto out;
        /* Scratch may have moved while the value was decoded. */
        if (nin) n = d->scratch + noff;
        if (vin) v = d->scratch + voff;
        seen_field = 1;
        list_size += entry_size(nl, vl);
        fields++;
        if (!over && ((max_list_size && list_size > max_list_size) || (max_fields && fields > max_fields))) over = 1;
        if (!over && emit && emit(ud, n, nl, v, vl, never)) { rc = MARCH_HPACK_ERR_CALLBACK; goto out; }
        if (add && table_add(&d->table, n, nl, v, vl) < 0) { rc = MARCH_HPACK_ERR_NOMEM; goto out; }
    }
    /* A block that ends with a required size update still missing left the
     * peer's table larger than we allowed. */
    if (d->update_required) rc = MARCH_HPACK_ERR_COMPRESSION;
    else if (over) rc = MARCH_HPACK_OVER_LIMIT;
out:
    free(name_copy);
    return rc;
}

/* Step over a string literal (§5.2): 0, or -1 if it runs past [end]. */
static int skip_string(const uint8_t **pp, const uint8_t *end,
                       const uint8_t **str, size_t *len, int *huffman) {
    const uint8_t *p = *pp;
    uint32_t n;
    if (p >= end) return -1;
    *huffman = (*p & 0x80) != 0;
    if (march_hpack_decode_int(&p, end, 7, &n) < 0 || n > (size_t)(end - p)) return -1;
    *str = p;
    *len = n;
    *pp = p + n;
    return 0;
}

int march_hpack_block_stable(const uint8_t *in, size_t len, march_hpack_path_t *path) {
    memset(path, 0, sizeof *path);
    const uint8_t *p = in, *end = len ? in + len : in;
    while (p < end) {
        const uint8_t *start = p, *str;
        size_t slen;
        int huff;
        uint32_t idx;
        if (*p & 0x80) {                                   /* §6.1 indexed */
            if (march_hpack_decode_int(&p, end, 7, &idx) < 0) return 0;
            continue;
        }
        if (*p & 0x60) return 0;                           /* §6.2.1 insertion, §6.3 size update */
        if (march_hpack_decode_int(&p, end, 4, &idx) < 0) return 0;
        if (idx == 0 && skip_string(&p, end, &str, &slen, &huff) < 0) return 0;
        if (skip_string(&p, end, &str, &slen, &huff) < 0) return 0;
        if ((idx == 4 || idx == 5) && path->end == 0) {    /* :path in the static table */
            path->start = (size_t)(start - in);
            path->end = (size_t)(p - in);
            path->str = str;
            path->str_len = slen;
            path->huffman = huff;
        }
    }
    return 1;
}

/* ── Encoder ─────────────────────────────────────────────────────────── */

/* The static table by name: open addressing on name_tag, each slot holding
 * the first index of a name (0: empty).  Entries that share a name are
 * adjacent in the table. */
#define STATIC_SLOTS 256u
static uint8_t g_static_slot[STATIC_SLOTS];
static uint32_t g_static_tag[MARCH_HPACK_STATIC_COUNT + 1];
static pthread_once_t g_static_once = PTHREAD_ONCE_INIT;

static uint32_t static_hash(uint32_t tag) {
    return (tag * 2654435761u) >> 24;
}

static void build_static_index(void) {
    for (uint32_t i = 1; i <= MARCH_HPACK_STATIC_COUNT; i++) {
        const march_hpack_static_entry_t *s = &march_hpack_static[i];
        g_static_tag[i] = name_tag((const uint8_t *)s->name, s->name_len);
        if (i > 1 && strcmp(s->name, march_hpack_static[i - 1].name) == 0) continue;
        uint32_t h = static_hash(g_static_tag[i]);
        while (g_static_slot[h]) h = (h + 1) & (STATIC_SLOTS - 1);
        g_static_slot[h] = (uint8_t)i;
    }
}

/* The first static index named [name], or 0. */
static uint32_t static_find(const uint8_t *name, size_t nlen, uint32_t tag) {
    for (uint32_t h = static_hash(tag); g_static_slot[h]; h = (h + 1) & (STATIC_SLOTS - 1)) {
        uint32_t i = g_static_slot[h];
        if (g_static_tag[i] == tag && march_hpack_static[i].name_len == nlen
            && memcmp(march_hpack_static[i].name, name, nlen) == 0) return i;
    }
    return 0;
}

void march_hpack_encoder_init(march_hpack_encoder_t *e) {
    pthread_once(&g_static_once, build_static_index);
    memset(e, 0, sizeof *e);
    e->table.max_size = MARCH_HPACK_DEFAULT_TABLE_SIZE;
    e->huffman = 1;
}

void march_hpack_encoder_free(march_hpack_encoder_t *e) {
    table_free(&e->table);
    memset(e, 0, sizeof *e);
}

void march_hpack_encoder_set_max(march_hpack_encoder_t *e, size_t peer_max) {
    size_t eff = peer_max < MARCH_HPACK_DEFAULT_TABLE_SIZE ? peer_max : MARCH_HPACK_DEFAULT_TABLE_SIZE;
    size_t cur = e->pending_update ? e->pending_min : e->table.max_size;
    e->pending_min = eff < cur ? eff : cur;
    e->pending_max = eff;
    e->pending_update = 1;
}

int march_hpack_encode_begin(march_hpack_encoder_t *e, march_hpack_buf_t *out) {
    if (!e->pending_update) return MARCH_HPACK_OK;
    if (e->pending_min < e->pending_max) {
        if (march_hpack_encode_int(out, 0x20, 5, (uint32_t)e->pending_min) < 0) return MARCH_HPACK_ERR_NOMEM;
        table_set_max(&e->table, e->pending_min);
    }
    if (march_hpack_encode_int(out, 0x20, 5, (uint32_t)e->pending_max) < 0) return MARCH_HPACK_ERR_NOMEM;
    table_set_max(&e->table, e->pending_max);
    e->pending_update = 0;
    return MARCH_HPACK_OK;
}

static int encode_string(const march_hpack_encoder_t *e, march_hpack_buf_t *out,
                         const uint8_t *s, size_t len) {
    if (len > HPACK_INT_MAX) return MARCH_HPACK_ERR_NOMEM;
    if (e->huffman) {
        size_t hl = march_hpack_huffman_encoded_len(s, len);
        if (hl <= len) {      /* ties go to Huffman, as in RFC 7541 C.6 */
            if (march_hpack_encode_int(out, 0x80, 7, (uint32_t)hl) < 0 ||
                march_hpack_huffman_encode(out, s, len) < 0) return MARCH_HPACK_ERR_NOMEM;
            return MARCH_HPACK_OK;
        }
    }
    if (march_hpack_encode_int(out, 0x00, 7, (uint32_t)len) < 0 || buf_put(out, s, len) < 0)
        return MARCH_HPACK_ERR_NOMEM;
    return MARCH_HPACK_OK;
}

/* Find [name]/[value]: *full is an index whose name and value both match,
 * *name_only one whose name does (0 = none).  Static first, then dynamic. */
static void encoder_find(const march_hpack_encoder_t *e, const uint8_t *name, size_t nlen,
                         const uint8_t *value, size_t vlen, uint32_t *full, uint32_t *name_only) {
    *full = 0; *name_only = 0;
    uint32_t tag = name_tag(name, nlen);
    uint32_t first = static_find(name, nlen, tag);
    *name_only = first;
    for (uint32_t i = first; i && i <= MARCH_HPACK_STATIC_COUNT; i++) {
        const march_hpack_static_entry_t *s = &march_hpack_static[i];
        if (i > first && (g_static_tag[i] != tag || s->name_len != nlen
                          || memcmp(s->name, name, nlen) != 0)) break;
        if (s->value_len == vlen && memcmp(s->value, value, vlen) == 0) { *full = i; return; }
    }
    for (uint32_t i = 0; i < e->table.count; i++) {
        const march_hpack_entry_t *d = table_get(&e->table, i);
        if (d->name_tag != tag || d->name_len != nlen || memcmp(d->data, name, nlen) != 0) continue;
        uint32_t idx = MARCH_HPACK_STATIC_COUNT + 1 + i;
        if (!*name_only) *name_only = idx;
        if (d->value_len == vlen && memcmp(d->data + nlen, value, vlen) == 0) { *full = idx; return; }
    }
}

/* A value longer than this is sent without indexing: it would push most of
 * a 4 KiB table out for one field that rarely repeats. */
#define HPACK_INDEX_VALUE_MAX 512

int march_hpack_encode_field(march_hpack_encoder_t *e, march_hpack_buf_t *out,
                             const uint8_t *name, size_t nlen,
                             const uint8_t *value, size_t vlen, int how) {
    uint32_t full, name_idx;
    encoder_find(e, name, nlen, value, vlen, &full, &name_idx);
    if (full && how != MARCH_HPACK_NEVER_INDEX) {
        return march_hpack_encode_int(out, 0x80, 7, full) < 0 ? MARCH_HPACK_ERR_NOMEM : MARCH_HPACK_OK;
    }
    int add = how == MARCH_HPACK_INDEX && vlen <= HPACK_INDEX_VALUE_MAX
              && entry_size(nlen, vlen) <= e->table.max_size;
    uint8_t first; int prefix;
    if (how == MARCH_HPACK_NEVER_INDEX) { first = 0x10; prefix = 4; }
    else if (add)                        { first = 0x40; prefix = 6; }
    else                                 { first = 0x00; prefix = 4; }
    if (march_hpack_encode_int(out, first, prefix, name_idx) < 0) return MARCH_HPACK_ERR_NOMEM;
    int rc;
    if (!name_idx && (rc = encode_string(e, out, name, nlen)) != MARCH_HPACK_OK) return rc;
    if ((rc = encode_string(e, out, value, vlen)) != MARCH_HPACK_OK) return rc;
    if (add && table_add(&e->table, name, nlen, value, vlen) < 0) return MARCH_HPACK_ERR_NOMEM;
    return MARCH_HPACK_OK;
}
