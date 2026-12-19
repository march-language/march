/* runtime/march_h2_frame.h — HTTP/2 frames (RFC 9113 §4, §6).
 *
 * Reading checks one frame on its own: its length against the type and the
 * advertised maximum, its stream id against the type, padding, and the
 * fields of fixed-size frames.  It says whether a problem is a connection
 * error or a stream error, with the error code RFC 9113 gives.  What depends
 * on the connection (stream states, CONTINUATION sequencing, flow-control
 * windows, which side may send what) is the connection layer's job.
 *
 * Writing appends frames to a march_hpack_buf_t, splitting a header block
 * into HEADERS + CONTINUATION and a body into DATA frames of at most the
 * peer's SETTINGS_MAX_FRAME_SIZE.  Flow control is the caller's: write only
 * as much DATA as the windows allow.
 *
 * No I/O, no allocation besides the output buffer.
 */
#ifndef MARCH_H2_FRAME_H
#define MARCH_H2_FRAME_H

#include "march_hpack.h"

#include <stddef.h>
#include <stdint.h>

/* The client connection preface (§3.4), 24 bytes. */
#define MARCH_H2_PREFACE     "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
#define MARCH_H2_PREFACE_LEN 24

#define MARCH_H2_FRAME_HEADER_LEN 9

/* §6 frame types. */
enum {
    MARCH_H2_DATA          = 0x0,
    MARCH_H2_HEADERS       = 0x1,
    MARCH_H2_PRIORITY      = 0x2,
    MARCH_H2_RST_STREAM    = 0x3,
    MARCH_H2_SETTINGS      = 0x4,
    MARCH_H2_PUSH_PROMISE  = 0x5,
    MARCH_H2_PING          = 0x6,
    MARCH_H2_GOAWAY        = 0x7,
    MARCH_H2_WINDOW_UPDATE = 0x8,
    MARCH_H2_CONTINUATION  = 0x9,
};

/* Flags. */
enum {
    MARCH_H2_FLAG_END_STREAM  = 0x01,
    MARCH_H2_FLAG_ACK         = 0x01,   /* SETTINGS, PING */
    MARCH_H2_FLAG_END_HEADERS = 0x04,
    MARCH_H2_FLAG_PADDED      = 0x08,
    MARCH_H2_FLAG_PRIORITY    = 0x20,
};

/* §7 error codes. */
enum {
    MARCH_H2_NO_ERROR            = 0x0,
    MARCH_H2_PROTOCOL_ERROR      = 0x1,
    MARCH_H2_INTERNAL_ERROR      = 0x2,
    MARCH_H2_FLOW_CONTROL_ERROR  = 0x3,
    MARCH_H2_SETTINGS_TIMEOUT    = 0x4,
    MARCH_H2_STREAM_CLOSED       = 0x5,
    MARCH_H2_FRAME_SIZE_ERROR    = 0x6,
    MARCH_H2_REFUSED_STREAM      = 0x7,
    MARCH_H2_CANCEL              = 0x8,
    MARCH_H2_COMPRESSION_ERROR   = 0x9,
    MARCH_H2_CONNECT_ERROR       = 0xa,
    MARCH_H2_ENHANCE_YOUR_CALM   = 0xb,
    MARCH_H2_INADEQUATE_SECURITY = 0xc,
    MARCH_H2_HTTP_1_1_REQUIRED   = 0xd,
};

/* §6.5.2 settings, plus RFC 8441 and RFC 9218 ones. */
enum {
    MARCH_H2_SETTINGS_HEADER_TABLE_SIZE      = 0x1,
    MARCH_H2_SETTINGS_ENABLE_PUSH            = 0x2,
    MARCH_H2_SETTINGS_MAX_CONCURRENT_STREAMS = 0x3,
    MARCH_H2_SETTINGS_INITIAL_WINDOW_SIZE    = 0x4,
    MARCH_H2_SETTINGS_MAX_FRAME_SIZE         = 0x5,
    MARCH_H2_SETTINGS_MAX_HEADER_LIST_SIZE   = 0x6,
    MARCH_H2_SETTINGS_ENABLE_CONNECT_PROTOCOL = 0x8,
    MARCH_H2_SETTINGS_NO_RFC7540_PRIORITIES  = 0x9,
};

#define MARCH_H2_DEFAULT_MAX_FRAME_SIZE   16384u
#define MARCH_H2_MAX_MAX_FRAME_SIZE       16777215u
#define MARCH_H2_DEFAULT_WINDOW_SIZE      65535u
#define MARCH_H2_MAX_WINDOW_SIZE          0x7fffffffu

typedef struct {
    uint32_t length;      /* 24 bits */
    uint8_t  type;
    uint8_t  flags;
    uint32_t stream_id;   /* reserved bit cleared */
} march_h2_frame_header_t;

/* Read the 9-byte header at [p] (the caller has 9 bytes). */
void march_h2_read_frame_header(const uint8_t *p, march_h2_frame_header_t *h);

/* One frame, checked.  Which fields are set depends on the type. */
typedef struct {
    march_h2_frame_header_t hdr;
    /* DATA: the data.  HEADERS, PUSH_PROMISE, CONTINUATION: the header block
     * fragment.  GOAWAY: the debug data.  SETTINGS: the 6-byte entries.
     * PING: the 8 opaque bytes.  Padding and priority fields are removed. */
    const uint8_t *payload;
    size_t         payload_len;
    /* The number of bytes of this frame that count against flow control:
     * a DATA frame's whole length, padding included (§6.1). */
    uint32_t       flow_len;
    /* HEADERS with PRIORITY, and PRIORITY. */
    int            has_priority;
    int            exclusive;
    uint32_t       dependency;
    uint8_t        weight;           /* as sent; the weight is this + 1 */
    uint32_t       error_code;       /* RST_STREAM, GOAWAY */
    uint32_t       last_stream_id;   /* GOAWAY */
    uint32_t       promised_id;      /* PUSH_PROMISE */
    uint32_t       window_increment; /* WINDOW_UPDATE */
} march_h2_frame_t;

enum {
    MARCH_H2_FRAME_OK = 0,
    /* A type this endpoint does not know: ignore it (§4.1, §5.5). */
    MARCH_H2_FRAME_IGNORE,
    /* The stream named in the frame is to be reset with *err. */
    MARCH_H2_FRAME_STREAM_ERROR,
    /* The connection is to be closed with GOAWAY carrying *err. */
    MARCH_H2_FRAME_CONN_ERROR,
};

/* Check the frame whose header is [h] and whose payload (h->length bytes)
 * is at [payload].  [max_frame_size] is our SETTINGS_MAX_FRAME_SIZE. */
int march_h2_parse_frame(const march_h2_frame_header_t *h, const uint8_t *payload,
                         uint32_t max_frame_size, march_h2_frame_t *out, uint32_t *err);

/* Check one SETTINGS entry's value (§6.5.2).  Returns MARCH_H2_FRAME_OK or
 * MARCH_H2_FRAME_CONN_ERROR with *err.  Unknown identifiers are fine. */
int march_h2_check_setting(uint16_t id, uint32_t value, uint32_t *err);
/* Read entry [i] of a parsed SETTINGS frame. */
void march_h2_setting_at(const march_h2_frame_t *f, size_t i, uint16_t *id, uint32_t *value);
static inline size_t march_h2_settings_count(const march_h2_frame_t *f) { return f->payload_len / 6; }

/* ── Writing ─────────────────────────────────────────────────────────── */

typedef struct { uint16_t id; uint32_t value; } march_h2_setting_t;

int march_h2_write_frame_header(march_hpack_buf_t *b, uint32_t length, uint8_t type,
                                uint8_t flags, uint32_t stream_id);
int march_h2_write_settings(march_hpack_buf_t *b, const march_h2_setting_t *s, size_t n);
int march_h2_write_settings_ack(march_hpack_buf_t *b);
int march_h2_write_ping(march_hpack_buf_t *b, int ack, const uint8_t opaque[8]);
int march_h2_write_goaway(march_hpack_buf_t *b, uint32_t last_stream_id, uint32_t code,
                          const uint8_t *debug, size_t debug_len);
int march_h2_write_rst_stream(march_hpack_buf_t *b, uint32_t stream_id, uint32_t code);
int march_h2_write_window_update(march_hpack_buf_t *b, uint32_t stream_id, uint32_t increment);
/* A header block as HEADERS, then CONTINUATION frames, each at most
 * [max_frame_size]; END_HEADERS on the last, END_STREAM on the HEADERS. */
int march_h2_write_headers(march_hpack_buf_t *b, uint32_t stream_id, const uint8_t *block,
                           size_t len, int end_stream, uint32_t max_frame_size);
/* [len] bytes as DATA frames of at most [max_frame_size]; END_STREAM on the
 * last when [end_stream].  An empty body with end_stream is one empty frame. */
int march_h2_write_data(march_hpack_buf_t *b, uint32_t stream_id, const uint8_t *data,
                        size_t len, int end_stream, uint32_t max_frame_size);

#endif
