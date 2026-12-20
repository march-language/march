/* runtime/march_h2_frame.c — HTTP/2 frames (RFC 9113).  See march_h2_frame.h. */

#include "march_h2_frame.h"

#include <string.h>

static uint32_t rd32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static void wr32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16); p[2] = (uint8_t)(v >> 8); p[3] = (uint8_t)v;
}

void march_h2_read_frame_header(const uint8_t *p, march_h2_frame_header_t *h) {
    h->length    = ((uint32_t)p[0] << 16) | ((uint32_t)p[1] << 8) | p[2];
    h->type      = p[3];
    h->flags     = p[4];
    h->stream_id = rd32(p + 5) & 0x7fffffffu;   /* the reserved bit is ignored (§4.1) */
}

#define CONN(code)   do { *err = (code); return MARCH_H2_FRAME_CONN_ERROR; } while (0)
#define STREAM(code) do { *err = (code); return MARCH_H2_FRAME_STREAM_ERROR; } while (0)

/* Strip the Pad Length byte and the padding of a PADDED frame (§6.1, §6.2,
 * §6.6).  [p]/[len] are what follows the pad-length byte's position. */
static int strip_padding(const march_h2_frame_header_t *h, const uint8_t **p, size_t *len,
                         size_t fixed, uint32_t *err) {
    if (!(h->flags & MARCH_H2_FLAG_PADDED)) {
        if (*len < fixed) CONN(MARCH_H2_FRAME_SIZE_ERROR);
        return MARCH_H2_FRAME_OK;
    }
    if (*len < 1 + fixed) CONN(MARCH_H2_FRAME_SIZE_ERROR);
    size_t pad = (*p)[0];
    (*p)++; (*len)--;
    /* Padding that is not shorter than what remains is a PROTOCOL_ERROR. */
    if (pad > *len - fixed) CONN(MARCH_H2_PROTOCOL_ERROR);
    *len -= pad;
    return MARCH_H2_FRAME_OK;
}

int march_h2_parse_frame(const march_h2_frame_header_t *h, const uint8_t *payload,
                         uint32_t max_frame_size, march_h2_frame_t *out, uint32_t *err) {
    memset(out, 0, sizeof *out);
    out->hdr = *h;
    *err = MARCH_H2_NO_ERROR;
    const uint8_t *p = payload;
    size_t len = h->length;
    uint32_t sid = h->stream_id;

    /* §4.2: too large.  A frame that could change the state of the whole
     * connection makes it a connection error. */
    if (h->length > max_frame_size) {
        if (sid == 0 || h->type == MARCH_H2_HEADERS || h->type == MARCH_H2_PUSH_PROMISE ||
            h->type == MARCH_H2_CONTINUATION || h->type == MARCH_H2_SETTINGS)
            CONN(MARCH_H2_FRAME_SIZE_ERROR);
        STREAM(MARCH_H2_FRAME_SIZE_ERROR);
    }

    switch (h->type) {
    case MARCH_H2_DATA: {                                         /* §6.1 */
        if (sid == 0) CONN(MARCH_H2_PROTOCOL_ERROR);
        int rc = strip_padding(h, &p, &len, 0, err);
        if (rc != MARCH_H2_FRAME_OK) return rc;
        out->payload = p; out->payload_len = len;
        out->flow_len = h->length;
        return MARCH_H2_FRAME_OK;
    }
    case MARCH_H2_HEADERS: {                                      /* §6.2 */
        if (sid == 0) CONN(MARCH_H2_PROTOCOL_ERROR);
        size_t fixed = (h->flags & MARCH_H2_FLAG_PRIORITY) ? 5 : 0;
        int rc = strip_padding(h, &p, &len, fixed, err);
        if (rc != MARCH_H2_FRAME_OK) return rc;
        if (fixed) {
            uint32_t d = rd32(p);
            out->has_priority = 1;
            out->exclusive = (d >> 31) != 0;
            out->dependency = d & 0x7fffffffu;
            out->weight = p[4];
            p += 5; len -= 5;
        }
        /* Set before the stream error below: the connection still decodes
         * the block, or HPACK falls out of step with the peer. */
        out->payload = p; out->payload_len = len;
        /* §5.3.1 (RFC 7540): a stream cannot depend on itself. */
        if (fixed && out->dependency == sid) STREAM(MARCH_H2_PROTOCOL_ERROR);
        return MARCH_H2_FRAME_OK;
    }
    case MARCH_H2_PRIORITY:                                       /* §6.3 */
        if (sid == 0) CONN(MARCH_H2_PROTOCOL_ERROR);
        if (len != 5) STREAM(MARCH_H2_FRAME_SIZE_ERROR);
        {
            uint32_t d = rd32(p);
            out->has_priority = 1;
            out->exclusive = (d >> 31) != 0;
            out->dependency = d & 0x7fffffffu;
            out->weight = p[4];
            if (out->dependency == sid) STREAM(MARCH_H2_PROTOCOL_ERROR);
        }
        return MARCH_H2_FRAME_OK;
    case MARCH_H2_RST_STREAM:                                     /* §6.4 */
        if (sid == 0) CONN(MARCH_H2_PROTOCOL_ERROR);
        if (len != 4) CONN(MARCH_H2_FRAME_SIZE_ERROR);
        out->error_code = rd32(p);
        return MARCH_H2_FRAME_OK;
    case MARCH_H2_SETTINGS:                                       /* §6.5 */
        if (sid != 0) CONN(MARCH_H2_PROTOCOL_ERROR);
        if (h->flags & MARCH_H2_FLAG_ACK) {
            if (len != 0) CONN(MARCH_H2_FRAME_SIZE_ERROR);
            return MARCH_H2_FRAME_OK;
        }
        if (len % 6 != 0) CONN(MARCH_H2_FRAME_SIZE_ERROR);
        for (size_t i = 0; i < len; i += 6) {
            uint16_t id = (uint16_t)((p[i] << 8) | p[i + 1]);
            int rc = march_h2_check_setting(id, rd32(p + i + 2), err);
            if (rc != MARCH_H2_FRAME_OK) return rc;
        }
        out->payload = p; out->payload_len = len;
        return MARCH_H2_FRAME_OK;
    case MARCH_H2_PUSH_PROMISE: {                                 /* §6.6 */
        if (sid == 0) CONN(MARCH_H2_PROTOCOL_ERROR);
        int rc = strip_padding(h, &p, &len, 4, err);
        if (rc != MARCH_H2_FRAME_OK) return rc;
        out->promised_id = rd32(p) & 0x7fffffffu;
        out->payload = p + 4; out->payload_len = len - 4;
        return MARCH_H2_FRAME_OK;
    }
    case MARCH_H2_PING:                                           /* §6.7 */
        if (sid != 0) CONN(MARCH_H2_PROTOCOL_ERROR);
        if (len != 8) CONN(MARCH_H2_FRAME_SIZE_ERROR);
        out->payload = p; out->payload_len = 8;
        return MARCH_H2_FRAME_OK;
    case MARCH_H2_GOAWAY:                                         /* §6.8 */
        if (sid != 0) CONN(MARCH_H2_PROTOCOL_ERROR);
        if (len < 8) CONN(MARCH_H2_FRAME_SIZE_ERROR);
        out->last_stream_id = rd32(p) & 0x7fffffffu;
        out->error_code = rd32(p + 4);
        out->payload = p + 8; out->payload_len = len - 8;
        return MARCH_H2_FRAME_OK;
    case MARCH_H2_WINDOW_UPDATE:                                  /* §6.9 */
        if (len != 4) CONN(MARCH_H2_FRAME_SIZE_ERROR);
        out->window_increment = rd32(p) & 0x7fffffffu;
        if (out->window_increment == 0) {
            if (sid == 0) CONN(MARCH_H2_PROTOCOL_ERROR);
            STREAM(MARCH_H2_PROTOCOL_ERROR);
        }
        return MARCH_H2_FRAME_OK;
    case MARCH_H2_CONTINUATION:                                   /* §6.10 */
        if (sid == 0) CONN(MARCH_H2_PROTOCOL_ERROR);
        out->payload = p; out->payload_len = len;
        return MARCH_H2_FRAME_OK;
    default:
        return MARCH_H2_FRAME_IGNORE;
    }
}

int march_h2_check_setting(uint16_t id, uint32_t v, uint32_t *err) {
    switch (id) {
    case MARCH_H2_SETTINGS_ENABLE_PUSH:
    case MARCH_H2_SETTINGS_ENABLE_CONNECT_PROTOCOL:
    case MARCH_H2_SETTINGS_NO_RFC7540_PRIORITIES:
        if (v > 1) CONN(MARCH_H2_PROTOCOL_ERROR);
        break;
    case MARCH_H2_SETTINGS_INITIAL_WINDOW_SIZE:
        if (v > MARCH_H2_MAX_WINDOW_SIZE) CONN(MARCH_H2_FLOW_CONTROL_ERROR);
        break;
    case MARCH_H2_SETTINGS_MAX_FRAME_SIZE:
        if (v < MARCH_H2_DEFAULT_MAX_FRAME_SIZE || v > MARCH_H2_MAX_MAX_FRAME_SIZE)
            CONN(MARCH_H2_PROTOCOL_ERROR);
        break;
    default:
        break;                                  /* unknown settings are ignored (§6.5.2) */
    }
    return MARCH_H2_FRAME_OK;
}

void march_h2_setting_at(const march_h2_frame_t *f, size_t i, uint16_t *id, uint32_t *value) {
    const uint8_t *p = f->payload + i * 6;
    *id = (uint16_t)((p[0] << 8) | p[1]);
    *value = rd32(p + 2);
}

/* ── Writing ─────────────────────────────────────────────────────────── */

int march_h2_write_frame_header(march_hpack_buf_t *b, uint32_t length, uint8_t type,
                                uint8_t flags, uint32_t stream_id) {
    if (length > MARCH_H2_MAX_MAX_FRAME_SIZE) return -1;
    if (march_hpack_buf_reserve(b, MARCH_H2_FRAME_HEADER_LEN) < 0) return -1;
    uint8_t *p = b->data + b->len;
    p[0] = (uint8_t)(length >> 16); p[1] = (uint8_t)(length >> 8); p[2] = (uint8_t)length;
    p[3] = type;
    p[4] = flags;
    wr32(p + 5, stream_id & 0x7fffffffu);
    b->len += MARCH_H2_FRAME_HEADER_LEN;
    return 0;
}

static int put(march_hpack_buf_t *b, const void *src, size_t n) {
    if (march_hpack_buf_reserve(b, n) < 0) return -1;
    if (n) memcpy(b->data + b->len, src, n);
    b->len += n;
    return 0;
}

int march_h2_write_settings(march_hpack_buf_t *b, const march_h2_setting_t *s, size_t n) {
    if (march_h2_write_frame_header(b, (uint32_t)(n * 6), MARCH_H2_SETTINGS, 0, 0) < 0) return -1;
    for (size_t i = 0; i < n; i++) {
        uint8_t e[6] = { (uint8_t)(s[i].id >> 8), (uint8_t)s[i].id };
        wr32(e + 2, s[i].value);
        if (put(b, e, 6) < 0) return -1;
    }
    return 0;
}

int march_h2_write_settings_ack(march_hpack_buf_t *b) {
    return march_h2_write_frame_header(b, 0, MARCH_H2_SETTINGS, MARCH_H2_FLAG_ACK, 0);
}

int march_h2_write_ping(march_hpack_buf_t *b, int ack, const uint8_t opaque[8]) {
    if (march_h2_write_frame_header(b, 8, MARCH_H2_PING, ack ? MARCH_H2_FLAG_ACK : 0, 0) < 0) return -1;
    return put(b, opaque, 8);
}

int march_h2_write_goaway(march_hpack_buf_t *b, uint32_t last_stream_id, uint32_t code,
                          const uint8_t *debug, size_t debug_len) {
    if (march_h2_write_frame_header(b, (uint32_t)(8 + debug_len), MARCH_H2_GOAWAY, 0, 0) < 0) return -1;
    uint8_t f[8];
    wr32(f, last_stream_id & 0x7fffffffu);
    wr32(f + 4, code);
    if (put(b, f, 8) < 0) return -1;
    return put(b, debug, debug_len);
}

int march_h2_write_rst_stream(march_hpack_buf_t *b, uint32_t stream_id, uint32_t code) {
    if (march_h2_write_frame_header(b, 4, MARCH_H2_RST_STREAM, 0, stream_id) < 0) return -1;
    uint8_t f[4];
    wr32(f, code);
    return put(b, f, 4);
}

int march_h2_write_window_update(march_hpack_buf_t *b, uint32_t stream_id, uint32_t increment) {
    if (increment == 0 || increment > MARCH_H2_MAX_WINDOW_SIZE) return -1;
    if (march_h2_write_frame_header(b, 4, MARCH_H2_WINDOW_UPDATE, 0, stream_id) < 0) return -1;
    uint8_t f[4];
    wr32(f, increment);
    return put(b, f, 4);
}

int march_h2_write_headers(march_hpack_buf_t *b, uint32_t stream_id, const uint8_t *block,
                           size_t len, int end_stream, uint32_t max_frame_size) {
    if (stream_id == 0 || max_frame_size == 0) return -1;
    size_t first = len < max_frame_size ? len : max_frame_size;
    uint8_t flags = (uint8_t)((end_stream ? MARCH_H2_FLAG_END_STREAM : 0) |
                              (first == len ? MARCH_H2_FLAG_END_HEADERS : 0));
    if (march_h2_write_frame_header(b, (uint32_t)first, MARCH_H2_HEADERS, flags, stream_id) < 0 ||
        put(b, block, first) < 0) return -1;
    size_t off = first;
    while (off < len) {
        size_t n = len - off < max_frame_size ? len - off : max_frame_size;
        uint8_t fl = off + n == len ? MARCH_H2_FLAG_END_HEADERS : 0;
        if (march_h2_write_frame_header(b, (uint32_t)n, MARCH_H2_CONTINUATION, fl, stream_id) < 0 ||
            put(b, block + off, n) < 0) return -1;
        off += n;
    }
    return 0;
}

int march_h2_write_data(march_hpack_buf_t *b, uint32_t stream_id, const uint8_t *data,
                        size_t len, int end_stream, uint32_t max_frame_size) {
    if (stream_id == 0 || max_frame_size == 0) return -1;
    size_t off = 0;
    do {
        size_t n = len - off < max_frame_size ? len - off : max_frame_size;
        uint8_t fl = (end_stream && off + n == len) ? MARCH_H2_FLAG_END_STREAM : 0;
        if (march_h2_write_frame_header(b, (uint32_t)n, MARCH_H2_DATA, fl, stream_id) < 0 ||
            put(b, n ? data + off : NULL, n) < 0) return -1;
        off += n;
    } while (off < len);
    return 0;
}
