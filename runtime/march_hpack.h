/* runtime/march_hpack.h — HPACK (RFC 7541), the HTTP/2 header compression.
 *
 * A decoder and an encoder, each with its own dynamic table: an HTTP/2
 * connection has one of each, the decoder for the header blocks the peer
 * sends and the encoder for the ones we send.  Neither does any I/O and
 * neither knows about frames: the caller hands the decoder one complete
 * header block (a HEADERS frame's fragment joined with its CONTINUATIONs)
 * and gets the fields back through a callback; the encoder appends to a
 * growable byte buffer.
 *
 * Not thread-safe: a decoder or encoder belongs to one connection, which is
 * driven by one thread at a time.
 *
 * The static table and the Huffman code are generated from the RFC text
 * (march_hpack_tables.h, scripts/gen-hpack-tables.py).  Design:
 * specs/plans/http2-http3-udp-plan.md, Part 2, track 2A.
 */
#ifndef MARCH_HPACK_H
#define MARCH_HPACK_H

#include <stddef.h>
#include <stdint.h>

/* ── Results ──────────────────────────────────────────────────────────── */

enum {
    MARCH_HPACK_OK              =  0,
    /* The block decoded, and the dynamic table is in step with the peer's,
     * but the header list passed the caller's limits: fields stopped being
     * emitted at the first one over.  HTTP/2 answers the stream with 431. */
    MARCH_HPACK_OVER_LIMIT      =  1,
    /* Malformed or hostile input.  The table may be out of step with the
     * peer's; HTTP/2 treats this as a connection error, COMPRESSION_ERROR. */
    MARCH_HPACK_ERR_COMPRESSION = -1,
    MARCH_HPACK_ERR_NOMEM       = -2,
    /* The emit callback returned non-zero; decoding stopped part-way, so the
     * table is out of step: a connection error as well. */
    MARCH_HPACK_ERR_CALLBACK    = -3,
};

/* ── Growable byte buffer (the encoder's output) ─────────────────────── */

typedef struct {
    uint8_t *data;
    size_t   len;
    size_t   cap;
} march_hpack_buf_t;

void march_hpack_buf_free(march_hpack_buf_t *b);
/* Make room for [extra] more bytes; 0 on success, -1 out of memory. */
int  march_hpack_buf_reserve(march_hpack_buf_t *b, size_t extra);

/* ── Dynamic table (shared by both directions) ───────────────────────── */

typedef struct {
    uint8_t  *data;       /* name bytes then value bytes, one allocation */
    uint32_t  name_len;
    uint32_t  value_len;
    uint32_t  name_tag;   /* a cheap digest of the name, for the encoder's search */
} march_hpack_entry_t;

typedef struct {
    march_hpack_entry_t *ring;   /* newest at [head], then older */
    uint32_t  cap;               /* power of two, or 0 */
    uint32_t  head;
    uint32_t  count;
    size_t    size;              /* RFC 7541 §4.1: sum of name + value + 32 */
    size_t    max_size;          /* the current limit (§4.2) */
    uint64_t  gen;               /* bumped by every change: equal values mean equal contents */
} march_hpack_table_t;

/* The §4.1 overhead counted for every entry. */
#define MARCH_HPACK_ENTRY_OVERHEAD 32
/* The initial SETTINGS_HEADER_TABLE_SIZE (RFC 9113 §6.5.2). */
#define MARCH_HPACK_DEFAULT_TABLE_SIZE 4096

/* ── Decoder ─────────────────────────────────────────────────────────── */

typedef struct {
    march_hpack_table_t table;
    /* The most a size update may ask for: our SETTINGS_HEADER_TABLE_SIZE. */
    size_t   settings_max;
    /* Set when settings_max dropped below the table's current limit: the
     * next block must start with a size update no larger than it (§4.2). */
    int      update_required;
    uint8_t *scratch;            /* Huffman-decoded strings */
    size_t   scratch_cap;
} march_hpack_decoder_t;

/* Called once per decoded field, in order.  The pointers are valid only
 * during the call.  [never_indexed] is set for a field the sender marked
 * "never indexed" (§6.2.3): an intermediary must keep it so.  Return 0 to
 * go on; anything else stops decoding with MARCH_HPACK_ERR_CALLBACK. */
typedef int (*march_hpack_emit_fn)(void *ud,
                                   const uint8_t *name, size_t name_len,
                                   const uint8_t *value, size_t value_len,
                                   int never_indexed);

void march_hpack_decoder_init(march_hpack_decoder_t *d, size_t settings_max);
void march_hpack_decoder_free(march_hpack_decoder_t *d);
/* We are changing our SETTINGS_HEADER_TABLE_SIZE (call it when the peer
 * acknowledges the SETTINGS frame that carried it). */
void march_hpack_decoder_set_settings_max(march_hpack_decoder_t *d, size_t settings_max);

/* Decode one complete header block.
 *
 * [max_list_size] bounds the header list as RFC 9113 §6.5.2 counts it (name
 * + value + 32 per field) and [max_fields] the number of fields; 0 means no
 * bound.  Once either is passed no more fields are emitted, but the rest of
 * the block is still decoded, insertions included, so the dynamic table
 * stays in step with the peer's and the connection can carry on: the result
 * is then MARCH_HPACK_OVER_LIMIT.  The work done is bounded by [len], which
 * the caller caps. */
int march_hpack_decode(march_hpack_decoder_t *d, const uint8_t *in, size_t len,
                       size_t max_list_size, size_t max_fields,
                       march_hpack_emit_fn emit, void *ud);

/* A block's :path, when it is a literal with an indexed name (how clients
 * that keep paths out of the table send it): in[start..end) is the whole
 * representation, [str] its string, still encoded.  start == end: none. */
typedef struct {
    size_t         start, end;
    const uint8_t *str;
    size_t         str_len;
    int            huffman;
} march_hpack_path_t;

/* Walk one block without decoding it.  1 if decoding it would leave the
 * dynamic table as it is (no insertion, no size update), so the same bytes
 * against a table with the same [gen] decode to the same fields; [path] is
 * then the first literal :path.  0 for any other block, malformed ones
 * included. */
int march_hpack_block_stable(const uint8_t *in, size_t len, march_hpack_path_t *path);

/* ── Encoder ─────────────────────────────────────────────────────────── */

typedef struct {
    march_hpack_table_t table;
    /* The table limit we choose, at most the peer's
     * SETTINGS_HEADER_TABLE_SIZE.  A change is announced by a size update at
     * the start of the next block. */
    size_t   pending_max;
    int      pending_update;
    /* A size update must announce the smallest limit used since the last
     * block, then the new one (§4.2). */
    size_t   pending_min;
    /* Use Huffman coding when it is no longer (1, the default) or never (0). */
    int      huffman;
} march_hpack_encoder_t;

/* How a field may be stored. */
enum {
    MARCH_HPACK_INDEX       = 0,   /* the encoder decides (the default) */
    MARCH_HPACK_NO_INDEX    = 1,   /* literal without indexing (§6.2.2) */
    MARCH_HPACK_NEVER_INDEX = 2,   /* literal never indexed (§6.2.3): secrets */
};

void march_hpack_encoder_init(march_hpack_encoder_t *e);
void march_hpack_encoder_free(march_hpack_encoder_t *e);
/* The peer's SETTINGS_HEADER_TABLE_SIZE changed (or our own preference):
 * the encoder uses min(size, MARCH_HPACK_DEFAULT_TABLE_SIZE). */
void march_hpack_encoder_set_max(march_hpack_encoder_t *e, size_t peer_max);

/* Start a header block: writes any pending size update.  Call once per
 * block, before its first field. */
int march_hpack_encode_begin(march_hpack_encoder_t *e, march_hpack_buf_t *out);
/* Append one field.  [how] is one of MARCH_HPACK_INDEX/NO_INDEX/NEVER_INDEX.
 * Names must already be lowercase: HTTP/2 requires it (RFC 9113 §8.2.1). */
int march_hpack_encode_field(march_hpack_encoder_t *e, march_hpack_buf_t *out,
                             const uint8_t *name, size_t name_len,
                             const uint8_t *value, size_t value_len, int how);

/* ── Primitives (exposed for the tests) ──────────────────────────────── */

/* §5.1: decode an integer with an N-bit prefix starting at *p.  Advances *p.
 * Returns 0, or -1 on truncation or a value past 2^31 - 1. */
int    march_hpack_decode_int(const uint8_t **p, const uint8_t *end, int prefix_bits, uint32_t *out);
/* Append an integer with an N-bit prefix; [first] holds the bits above the
 * prefix in the first byte. */
int    march_hpack_encode_int(march_hpack_buf_t *out, uint8_t first, int prefix_bits, uint32_t v);
/* §5.2 Huffman coding.  Decode returns the decoded length, or -1. */
size_t march_hpack_huffman_encoded_len(const uint8_t *s, size_t len);
int    march_hpack_huffman_encode(march_hpack_buf_t *out, const uint8_t *s, size_t len);
long   march_hpack_huffman_decode(const uint8_t *in, size_t len, uint8_t *out, size_t out_cap);

#endif
