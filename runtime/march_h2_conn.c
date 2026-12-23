/* runtime/march_h2_conn.c — one HTTP/2 server connection.  See the header. */

#include "march_h2_conn.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* ── Streams ─────────────────────────────────────────────────────────── */

enum {
    ST_OPEN = 1,      /* receiving the request */
    ST_WAITING,       /* request complete (half-closed remote): waiting on the handler */
    ST_SENDING,       /* response headers out; DATA left waiting on a window */
};

typedef struct h2_stream {
    struct h2_stream *next, *prev;   /* every stream, newest first */
    struct h2_stream *chain;         /* the next in its by_id bucket */
    uint32_t id;
    int      state;
    int      reset;            /* reset (by either side) while its request was out */
    int      queued;           /* its request is in the ready queue or with a handler */
    int      end_stream_seen;  /* the request's END_STREAM arrived */
    int      discard;          /* answered early (413/431/400): drop the rest of its DATA */
    int64_t  send_window;      /* may go negative (§6.9.2) */
    uint32_t recv_window;      /* what the peer may still send on it */
    uint32_t recv_unacked;     /* received since our last WINDOW_UPDATE for it */
    march_h2_request_t *req;   /* being received (ST_OPEN) */
    march_hpack_buf_t   body;
    size_t   header_bytes;     /* the request's header list, counted against max_request_bytes */
    int      has_cl;
    uint64_t content_length;
    uint8_t *out;              /* response DATA not yet sent */
    size_t   out_len, out_pos;
    size_t   held;             /* body bytes kept: connection credit owed back */
    int64_t  progress_ms;      /* when the request last moved (ST_OPEN) */
} h2_stream_t;

/* A leaky bucket: each event adds flood_window_ms, and it drains by the
 * event's limit every millisecond. */
typedef struct { int64_t level, at; } bucket_t;

/* Buckets of the stream index.  Client ids are odd and rise by 2, so the
 * default 128 concurrent streams in id order make chains of at most two. */
#define H2_ID_BUCKETS 64u
#define H2_ID_BUCKET(id) (((id) >> 1) & (H2_ID_BUCKETS - 1))

struct march_h2_conn {
    march_h2_config_t cfg;
    march_hpack_decoder_t dec;
    march_hpack_encoder_t enc;
    march_hpack_buf_t out;     /* bytes to send, from out_off */
    size_t   out_off;
    march_hpack_buf_t in;      /* a partial frame */
    size_t   preface_got;      /* bytes of the client preface matched */
    int      got_settings;     /* the peer's first SETTINGS arrived */
    int      failed;
    int      goaway_sent, goaway_recv;
    uint32_t last_stream_id;   /* highest client stream processed */
    h2_stream_t *streams;
    h2_stream_t *by_id[H2_ID_BUCKETS];   /* the same streams, for find_stream */
    uint32_t nstreams;
    /* The peer's settings. */
    uint32_t peer_max_frame;
    uint32_t peer_initial_window;
    int64_t  send_window;      /* connection */
    uint32_t recv_window, recv_unacked;
    /* A header block in progress. */
    uint32_t hb_stream;        /* 0: none */
    int      hb_end_stream;
    int      hb_stream_error;  /* the HEADERS frame itself was a stream error (code) */
    uint32_t hb_error_code;
    uint32_t hb_continuations;
    march_hpack_buf_t hb;
    /* Ready requests, oldest first. */
    march_h2_request_t *ready_head, *ready_tail;
    /* Response DATA waiting on windows, over every stream. */
    size_t   stream_pending;
    /* Timers (milliseconds on cfg.now_ms's clock). */
    int64_t  created_ms;       /* the preface and first SETTINGS are due from here */
    int64_t  idle_since;       /* the last stream closed (or SETTINGS arrived) */
    int64_t  hb_started;       /* the open header block's HEADERS frame */
    int64_t  send_progress;    /* queued output last shrank, or started waiting */
    int      send_waiting;     /* output is queued (send_progress runs) */
    int      freeing;          /* march_h2_conn_free: send nothing more */
    /* Floods (march_h2_config_t). */
    bucket_t resets, priorities, settings, empties, tiny_updates;
    /* Control replies not yet sent, in two generations: ctl_old were queued
     * before output byte ctl_mark, ctl_new after it.  Sending past the mark
     * retires the old ones, so the sum never undercounts. */
    uint32_t ctl_old, ctl_new;
    uint64_t ctl_mark, sent_total;
    /* Streams we reset lately (a ring).  Their frames already in flight are
     * dropped without another RST_STREAM (§5.1), which would count against
     * a client whose only fault was one refused upload. */
    uint32_t cut[128];
    uint32_t cut_n;
};

static int64_t clock_now(const march_h2_conn_t *c) {
    if (c->cfg.now_ms) return c->cfg.now_ms();
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void give_back(march_h2_conn_t *c, size_t n);

void march_h2_config_default(march_h2_config_t *cfg, size_t max_request_bytes, int tls) {
    memset(cfg, 0, sizeof *cfg);
    cfg->max_concurrent_streams = 128;
    cfg->initial_window = 1u << 20;
    size_t cw = max_request_bytes;
    if (cw < MARCH_H2_DEFAULT_WINDOW_SIZE) cw = MARCH_H2_DEFAULT_WINDOW_SIZE;
    if (cw > MARCH_H2_MAX_WINDOW_SIZE) cw = MARCH_H2_MAX_WINDOW_SIZE;
    cfg->connection_window = (uint32_t)cw;
    cfg->max_request_bytes = max_request_bytes;
    cfg->max_header_list = 65536;
    cfg->max_header_fields = 64;
    cfg->max_header_block = 2 * 65536;
    cfg->max_continuations = 128;
    cfg->tls = tls;
    cfg->max_output = 4u << 20;
    cfg->flood_window_ms = 30000;
    cfg->max_resets = 1000;
    cfg->max_priority = 1000;
    cfg->max_settings = 100;
    cfg->max_empty = 1000;
    cfg->max_tiny_updates = 1000;
    cfg->max_control_queued = 1000;
}

void march_h2_request_free(march_h2_request_t *r) {
    if (!r) return;
    free(r->mem);
    free(r->body_mem);
    free(r);
}

static h2_stream_t *find_stream(march_h2_conn_t *c, uint32_t id) {
    for (h2_stream_t *s = c->by_id[H2_ID_BUCKET(id)]; s; s = s->chain)
        if (s->id == id) return s;
    return NULL;
}

static void stream_link(march_h2_conn_t *c, h2_stream_t *s) {
    h2_stream_t **b = &c->by_id[H2_ID_BUCKET(s->id)];
    s->chain = *b;
    *b = s;
    s->next = c->streams;
    if (s->next) s->next->prev = s;
    c->streams = s;
    c->nstreams++;
}

static void stream_unlink(march_h2_conn_t *c, h2_stream_t *s) {
    h2_stream_t **pp = &c->by_id[H2_ID_BUCKET(s->id)];
    while (*pp != s) pp = &(*pp)->chain;
    *pp = s->chain;
    if (s->prev) s->prev->next = s->next;
    else c->streams = s->next;
    if (s->next) s->next->prev = s->prev;
    c->nstreams--;
}

/* Drop [s]'s unsent response DATA. */
static void drop_out(march_h2_conn_t *c, h2_stream_t *s) {
    c->stream_pending -= s->out_len - s->out_pos;
    free(s->out);
    s->out = NULL;
    s->out_len = s->out_pos = 0;
}

/* [s] is gone: its body's share of the budget comes back. */
static void stream_remove(march_h2_conn_t *c, h2_stream_t *s) {
    stream_unlink(c, s);
    drop_out(c, s);
    size_t held = s->held;
    march_h2_request_free(s->req);
    march_hpack_buf_free(&s->body);
    free(s);
    if (c->nstreams == 0) c->idle_since = clock_now(c);
    give_back(c, held);
}

/* ── Output ──────────────────────────────────────────────────────────── */

const uint8_t *march_h2_conn_output(const march_h2_conn_t *c, size_t *len) {
    *len = c->out.len - c->out_off;
    return c->out.data ? c->out.data + c->out_off : NULL;
}

void march_h2_conn_consume_output(march_h2_conn_t *c, size_t n) {
    if (n) c->send_progress = clock_now(c);
    c->out_off += n;
    c->sent_total += n;
    if (c->out_off >= c->out.len) {
        c->ctl_old = c->ctl_new = 0;
    } else if (c->sent_total >= c->ctl_mark) {
        c->ctl_old = c->ctl_new;
        c->ctl_new = 0;
        c->ctl_mark = c->sent_total + (c->out.len - c->out_off);
    }
    if (c->out_off >= c->out.len) {
        c->out_off = c->out.len = 0;
        if (c->out.cap > 256 * 1024) {           /* do not keep a peak-sized buffer */
            march_hpack_buf_free(&c->out);
        }
    } else if (c->out_off > 64 * 1024 && c->out_off > c->out.len / 2) {
        memmove(c->out.data, c->out.data + c->out_off, c->out.len - c->out_off);
        c->out.len -= c->out_off;
        c->out_off = 0;
    }
}

/* Out of memory while writing frames: the connection cannot go on. */
static void oom(march_h2_conn_t *c) { c->failed = 1; }

static void conn_error(march_h2_conn_t *c, uint32_t code) {
    if (c->failed) return;
    if (march_h2_write_goaway(&c->out, c->last_stream_id, code, NULL, 0) != 0) {}
    c->goaway_sent = 1;
    c->failed = 1;
}

/* ── Floods ──────────────────────────────────────────────────────────── */

/* One more event of [b]'s kind, [max] allowed per window: over it, the
 * connection is finished. */
static void spend(march_h2_conn_t *c, bucket_t *b, uint32_t max) {
    int64_t now = clock_now(c), idle = now - b->at;
    if (idle >= c->cfg.flood_window_ms || idle * (int64_t)max >= b->level) b->level = 0;
    else if (idle > 0) b->level -= idle * (int64_t)max;
    b->at = now;
    b->level += c->cfg.flood_window_ms;
    if (b->level > (int64_t)max * c->cfg.flood_window_ms) conn_error(c, MARCH_H2_ENHANCE_YOUR_CALM);
}

/* Real work gives [n] events back. */
static void earn(march_h2_conn_t *c, bucket_t *b, int n) {
    b->level -= n * c->cfg.flood_window_ms;
    if (b->level < 0) b->level = 0;
}

/* A reply the peer provoked has just been queued. */
static void control_queued(march_h2_conn_t *c) {
    if (c->ctl_old + c->ctl_new == 0) c->ctl_mark = c->sent_total + (c->out.len - c->out_off);
    c->ctl_new++;
    if (c->ctl_old + c->ctl_new > c->cfg.max_control_queued) conn_error(c, MARCH_H2_ENHANCE_YOUR_CALM);
}

static void note_cut(march_h2_conn_t *c, uint32_t id) {
    c->cut[c->cut_n++ % (sizeof c->cut / sizeof c->cut[0])] = id;
}

static int was_cut(const march_h2_conn_t *c, uint32_t id) {
    for (size_t i = 0; i < sizeof c->cut / sizeof c->cut[0]; i++)
        if (c->cut[i] == id) return 1;
    return 0;
}

/* RST_STREAM for something the peer did wrong.  It counts as a reset like
 * the peer's own: a frame made malformed on purpose must not buy a cheaper
 * cancel than RST_STREAM does (MadeYouReset). */
static void provoked_reset(march_h2_conn_t *c, uint32_t id, uint32_t code) {
    note_cut(c, id);
    if (march_h2_write_rst_stream(&c->out, id, code) != 0) { oom(c); return; }
    control_queued(c);
    spend(c, &c->resets, c->cfg.max_resets);
}

/* A stream error (§5.4.2): RST_STREAM, and the stream is gone.  One whose
 * request is out with a handler keeps its slot (reset) until the handler's
 * answer comes back and is dropped. */
static void stream_error(march_h2_conn_t *c, uint32_t id, uint32_t code) {
    provoked_reset(c, id, code);
    h2_stream_t *s = find_stream(c, id);
    if (!s) return;
    if (s->queued) { s->reset = 1; drop_out(c, s); return; }
    stream_remove(c, s);
}

march_h2_conn_t *march_h2_conn_new(const march_h2_config_t *cfg) {
    march_h2_conn_t *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->cfg = *cfg;
    c->created_ms = c->idle_since = clock_now(c);
    march_hpack_decoder_init(&c->dec, MARCH_HPACK_DEFAULT_TABLE_SIZE);
    march_hpack_encoder_init(&c->enc);
    c->peer_max_frame = MARCH_H2_DEFAULT_MAX_FRAME_SIZE;
    c->peer_initial_window = MARCH_H2_DEFAULT_WINDOW_SIZE;
    c->send_window = MARCH_H2_DEFAULT_WINDOW_SIZE;
    c->recv_window = cfg->connection_window;
    march_h2_setting_t s[] = {
        { MARCH_H2_SETTINGS_MAX_CONCURRENT_STREAMS, cfg->max_concurrent_streams },
        { MARCH_H2_SETTINGS_INITIAL_WINDOW_SIZE,    cfg->initial_window },
        { MARCH_H2_SETTINGS_MAX_HEADER_LIST_SIZE,   (uint32_t)cfg->max_header_list },
    };
    if (march_h2_write_settings(&c->out, s, sizeof s / sizeof s[0]) != 0) goto fail;
    /* SETTINGS cannot set the connection window: raise it from 65,535. */
    if (cfg->connection_window > MARCH_H2_DEFAULT_WINDOW_SIZE &&
        march_h2_write_window_update(&c->out, 0,
            cfg->connection_window - MARCH_H2_DEFAULT_WINDOW_SIZE) != 0) goto fail;
    return c;
fail:
    march_h2_conn_free(c);
    return NULL;
}

void march_h2_conn_free(march_h2_conn_t *c) {
    if (!c) return;
    c->freeing = 1;
    while (c->streams) stream_remove(c, c->streams);
    while (c->ready_head) {
        march_h2_request_t *r = c->ready_head;
        c->ready_head = r->next;
        march_h2_request_free(r);
    }
    march_hpack_decoder_free(&c->dec);
    march_hpack_encoder_free(&c->enc);
    march_hpack_buf_free(&c->out);
    march_hpack_buf_free(&c->in);
    march_hpack_buf_free(&c->hb);
    free(c);
}

int march_h2_conn_started(const march_h2_conn_t *c) { return c->got_settings; }
uint32_t march_h2_conn_open_streams(const march_h2_conn_t *c) { return c->nstreams; }

int march_h2_conn_done(const march_h2_conn_t *c) {
    return c->failed || ((c->goaway_sent || c->goaway_recv) && c->nstreams == 0
                         && !c->ready_head);
}

void march_h2_conn_shutdown(march_h2_conn_t *c, uint32_t code) {
    if (c->goaway_sent || c->failed) return;
    if (march_h2_write_goaway(&c->out, c->last_stream_id, code, NULL, 0) != 0) { oom(c); return; }
    c->goaway_sent = 1;
}

/* ── Request header blocks (RFC 9113 §8.2, §8.3) ─────────────────────── */

enum { PS_METHOD, PS_SCHEME, PS_PATH, PS_AUTHORITY, PS_N };

typedef struct { size_t no, nl, vo, vl; } hb_field_t;

typedef struct {
    int      trailers;     /* a trailer block: no pseudo-headers, nothing kept */
    int      malformed;
    int      regular_seen;
    march_hpack_buf_t bytes;
    hb_field_t *f; size_t nf, fcap;
    long     ps_off[PS_N]; size_t ps_len[PS_N];
    int      has_cl;
    uint64_t cl;
    size_t   list_bytes;   /* §6.5.2 counting */
    size_t   cookie_bytes; size_t ncookies;
    int      nomem;
} hb_ctx_t;

static int buf_append(march_hpack_buf_t *b, const void *p, size_t n) {
    if (n == 0) return 0;
    if (march_hpack_buf_reserve(b, n) != 0) return -1;
    memcpy(b->data + b->len, p, n);
    b->len += n;
    return 0;
}

static int eq(const uint8_t *a, size_t al, const char *b) {
    size_t bl = strlen(b);
    return al == bl && memcmp(a, b, bl) == 0;
}

static int is_tchar_lower(uint8_t ch) {
    if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')) return 1;
    return ch != 0 && strchr("!#$%&'*+-.^_`|~", ch) != NULL;
}

static int bad_value_byte(const uint8_t *v, size_t n) {
    for (size_t i = 0; i < n; i++)
        if (v[i] == 0 || v[i] == '\r' || v[i] == '\n') return 1;
    return 0;
}

/* Fields that are HTTP/1.1 connection management, forbidden in HTTP/2. */
static int connection_specific(const uint8_t *n, size_t l) {
    return eq(n, l, "connection") || eq(n, l, "keep-alive") || eq(n, l, "proxy-connection")
        || eq(n, l, "transfer-encoding") || eq(n, l, "upgrade");
}

static int hb_emit(void *ud, const uint8_t *name, size_t nl,
                   const uint8_t *value, size_t vl, int never_indexed) {
    (void)never_indexed;
    hb_ctx_t *x = ud;
    if (x->malformed || x->nomem) return 0;    /* keep decoding: the table must stay in step */
    x->list_bytes += nl + vl + 32;
    if (nl == 0 || bad_value_byte(value, vl)) { x->malformed = 1; return 0; }
    if (name[0] == ':') {
        if (x->trailers || x->regular_seen) { x->malformed = 1; return 0; }
        int k = eq(name, nl, ":method") ? PS_METHOD : eq(name, nl, ":scheme") ? PS_SCHEME
              : eq(name, nl, ":path") ? PS_PATH : eq(name, nl, ":authority") ? PS_AUTHORITY : -1;
        if (k < 0 || x->ps_off[k] >= 0) { x->malformed = 1; return 0; }
        x->ps_off[k] = (long)x->bytes.len;
        x->ps_len[k] = vl;
        if (buf_append(&x->bytes, value, vl) != 0) x->nomem = 1;
        return 0;
    }
    x->regular_seen = 1;
    for (size_t i = 0; i < nl; i++)
        if (!is_tchar_lower(name[i])) { x->malformed = 1; return 0; }
    if (vl > 0 && (value[0] == ' ' || value[0] == '\t' ||
                   value[vl - 1] == ' ' || value[vl - 1] == '\t')) { x->malformed = 1; return 0; }
    if (connection_specific(name, nl)) { x->malformed = 1; return 0; }
    if (eq(name, nl, "te") && !eq(value, vl, "trailers")) { x->malformed = 1; return 0; }
    if (x->trailers) return 0;
    if (eq(name, nl, "content-length")) {
        if (vl == 0 || vl > 19) { x->malformed = 1; return 0; }
        uint64_t v = 0;
        for (size_t i = 0; i < vl; i++) {
            if (value[i] < '0' || value[i] > '9') { x->malformed = 1; return 0; }
            v = v * 10 + (uint64_t)(value[i] - '0');
        }
        if (x->has_cl && x->cl != v) { x->malformed = 1; return 0; }
        x->has_cl = 1; x->cl = v;
    }
    if (eq(name, nl, "cookie")) { x->cookie_bytes += vl; x->ncookies++; }
    if (x->nf == x->fcap) {
        size_t ncap = x->fcap ? x->fcap * 2 : 16;
        hb_field_t *nf = realloc(x->f, ncap * sizeof *nf);
        if (!nf) { x->nomem = 1; return 0; }
        x->f = nf; x->fcap = ncap;
    }
    hb_field_t *f = &x->f[x->nf++];
    f->no = x->bytes.len; f->nl = nl;
    if (buf_append(&x->bytes, name, nl) != 0) { x->nomem = 1; return 0; }
    f->vo = x->bytes.len; f->vl = vl;
    if (buf_append(&x->bytes, value, vl) != 0) x->nomem = 1;
    return 0;
}

static void hb_ctx_free(hb_ctx_t *x) {
    march_hpack_buf_free(&x->bytes);
    free(x->f);
}

enum { BUILD_OK = 0, BUILD_MALFORMED, BUILD_400, BUILD_NOMEM };

/* A host (from :authority or a host field) an HTTP/1.1-shaped Conn may
 * carry: not empty, no whitespace or control bytes, no userinfo (§8.3.1),
 * nothing that would start a path. */
static int bad_host(const uint8_t *h, size_t n) {
    if (n == 0) return 1;
    for (size_t i = 0; i < n; i++)
        if (h[i] <= ' ' || h[i] >= 0x7f || memchr("@/\\?#", h[i], 5)) return 1;
    return 0;
}

/* The request a validated header block describes. */
static int build_request(const hb_ctx_t *x, uint32_t sid, march_h2_request_t **out) {
    const uint8_t *B = x->bytes.data;
#define PS(k) (B + x->ps_off[k])
    if (x->ps_off[PS_METHOD] < 0 || x->ps_off[PS_SCHEME] < 0 || x->ps_off[PS_PATH] < 0)
        return BUILD_MALFORMED;
    const uint8_t *m = PS(PS_METHOD), *p = PS(PS_PATH), *sc = PS(PS_SCHEME);
    size_t ml = x->ps_len[PS_METHOD], pl = x->ps_len[PS_PATH], scl = x->ps_len[PS_SCHEME];
    if (ml == 0 || eq(m, ml, "CONNECT")) return BUILD_MALFORMED;
    for (size_t i = 0; i < ml; i++)
        if (m[i] <= ' ' || m[i] >= 0x7f) return BUILD_MALFORMED;
    if (!eq(sc, scl, "http") && !eq(sc, scl, "https")) return BUILD_MALFORMED;
    if (pl == 0) return BUILD_MALFORMED;
    if (p[0] != '/' && !(pl == 1 && p[0] == '*' && eq(m, ml, "OPTIONS"))) return BUILD_MALFORMED;
    for (size_t i = 0; i < pl; i++)
        if (p[i] <= ' ' || p[i] >= 0x7f) return BUILD_MALFORMED;
    /* :authority is the host; a host field that says otherwise is refused. */
    long host = -1;
    for (size_t i = 0; i < x->nf; i++)
        if (eq(B + x->f[i].no, x->f[i].nl, "host")) {
            if (host >= 0) return BUILD_400;         /* which one would a handler see? */
            host = (long)i;
        }
    /* One of the two is required (§8.3.1), as HTTP/1.1 requires Host. */
    if (host < 0 && x->ps_off[PS_AUTHORITY] < 0) return BUILD_400;
    if (host >= 0 ? bad_host(B + x->f[host].vo, x->f[host].vl)
                  : bad_host(PS(PS_AUTHORITY), x->ps_len[PS_AUTHORITY])) return BUILD_400;
    int add_host = 0;
    if (x->ps_off[PS_AUTHORITY] >= 0) {
        if (host >= 0) {
            const hb_field_t *h = &x->f[host];
            if (h->vl != x->ps_len[PS_AUTHORITY] ||
                memcmp(B + h->vo, PS(PS_AUTHORITY), h->vl) != 0) return BUILD_400;
        } else {
            add_host = 1;
        }
    }
    /* One allocation: the field array, then the bytes. */
    size_t nfields = x->nf + (size_t)add_host - (x->ncookies > 1 ? x->ncookies - 1 : 0);
    size_t bytes = ml + pl + (add_host ? 4 + x->ps_len[PS_AUTHORITY] : 0);
    for (size_t i = 0; i < x->nf; i++) bytes += x->f[i].nl + x->f[i].vl;
    if (x->ncookies > 1) bytes += 2 * (x->ncookies - 1);
    size_t hdr = nfields * sizeof(march_h2_field_t);
    march_h2_request_t *r = calloc(1, sizeof *r);
    char *mem = malloc(hdr + bytes + 1);
    if (!r || !mem) { free(r); free(mem); return BUILD_NOMEM; }
    r->mem = mem;
    r->stream_id = sid;
    r->fields = (march_h2_field_t *)(void *)mem;
    char *w = mem + hdr;
#define PUT(src, n) (memcpy(w, (src), (n)), w += (n), w - (n))
    r->method = PUT(m, ml); r->method_len = ml;
    r->path = PUT(p, pl);   r->path_len = pl;
    r->head = eq(m, ml, "HEAD");
    size_t k = 0;
    if (add_host) {
        march_h2_field_t *f = &r->fields[k++];
        f->name = PUT("host", 4); f->name_len = 4;
        f->value = PUT(PS(PS_AUTHORITY), x->ps_len[PS_AUTHORITY]);
        f->value_len = x->ps_len[PS_AUTHORITY];
    }
    int cookie_done = 0;
    for (size_t i = 0; i < x->nf; i++) {
        const hb_field_t *s = &x->f[i];
        int is_cookie = eq(B + s->no, s->nl, "cookie");
        if (is_cookie && x->ncookies > 1) {
            if (cookie_done) continue;
            cookie_done = 1;
            march_h2_field_t *f = &r->fields[k++];
            f->name = PUT("cookie", 6); f->name_len = 6;
            f->value = w;
            size_t vl = 0, seen = 0;
            for (size_t j = i; j < x->nf; j++) {
                const hb_field_t *t = &x->f[j];
                if (!eq(B + t->no, t->nl, "cookie")) continue;
                if (seen++) { memcpy(w, "; ", 2); w += 2; vl += 2; }
                memcpy(w, B + t->vo, t->vl); w += t->vl; vl += t->vl;
            }
            f->value_len = vl;
            continue;
        }
        march_h2_field_t *f = &r->fields[k++];
        f->name = PUT(B + s->no, s->nl); f->name_len = s->nl;
        f->value = PUT(B + s->vo, s->vl); f->value_len = s->vl;
    }
#undef PUT
#undef PS
    r->nfields = k;
    *out = r;
    return BUILD_OK;
}

/* ── Responses ───────────────────────────────────────────────────────── */

/* The Date field (RFC 9110 §6.6.1), refreshed once a second. */
static size_t http_date(char out[64]) {
    static _Thread_local time_t last;
    static _Thread_local char   cached[64];
    static _Thread_local size_t cached_len;
    time_t now = time(NULL);
    if (now != last || cached_len == 0) {
        struct tm tm;
        gmtime_r(&now, &tm);
        cached_len = strftime(cached, sizeof cached, "%a, %d %b %Y %H:%M:%S GMT", &tm);
        last = now;
    }
    memcpy(out, cached, cached_len);
    return cached_len;
}

/* All of [s]'s response is out (END_STREAM sent): the stream is closed.  A
 * request still arriving (an early 413/431/400) is cut with
 * RST_STREAM(NO_ERROR), as §8.1 allows. */
static void stream_sent_all(march_h2_conn_t *c, h2_stream_t *s) {
    if (!s->end_stream_seen) {
        if (march_h2_write_rst_stream(&c->out, s->id, MARCH_H2_NO_ERROR) != 0) oom(c);
        note_cut(c, s->id);
    }
    earn(c, &c->tiny_updates, 2);              /* its stream's and the connection's */
    stream_remove(c, s);
}

/* Send what the windows allow of [s]'s pending DATA. */
static void flush_stream(march_h2_conn_t *c, h2_stream_t *s) {
    while (s->out_pos < s->out_len) {
        int64_t avail = c->send_window < s->send_window ? c->send_window : s->send_window;
        if (avail > (int64_t)c->peer_max_frame) avail = c->peer_max_frame;
        if (avail <= 0) return;
        size_t n = s->out_len - s->out_pos;
        if ((int64_t)n > avail) n = (size_t)avail;
        int end = s->out_pos + n == s->out_len;
        if (march_h2_write_data(&c->out, s->id, s->out + s->out_pos, n, end,
                                c->peer_max_frame) != 0) { oom(c); return; }
        s->out_pos += n;
        c->stream_pending -= n;
        c->send_window -= (int64_t)n;
        s->send_window -= (int64_t)n;
    }
    stream_sent_all(c, s);
}

static void flush_all(march_h2_conn_t *c) {
    h2_stream_t *s = c->streams;
    while (s && c->send_window > 0 && !c->failed) {
        h2_stream_t *next = s->next;
        if (s->out) flush_stream(c, s);
        s = next;
    }
}

static int any_bad(const march_h2_field_t *f, size_t n) {
    for (size_t i = 0; i < n; i++)
        if (bad_value_byte((const uint8_t *)f[i].name, f[i].name_len)
            || bad_value_byte((const uint8_t *)f[i].value, f[i].value_len)
            || f[i].name_len == 0) return 1;
    return 0;
}

static int send_response(march_h2_conn_t *c, h2_stream_t *s, int status,
                         const march_h2_field_t *fields, size_t nfields,
                         const uint8_t *body, size_t body_len, int head_only) {
    static const char ise[] = "Internal Server Error";
    if (status < 200 || status > 999) status = status == 0 ? 200 : 500;
    if (any_bad(fields, nfields)) {
        fprintf(stderr, "march: http2: a response header holds CR, LF or NUL; answered 500\n");
        status = 500; fields = NULL; nfields = 0;
        body = (const uint8_t *)ise; body_len = sizeof ise - 1;
    }
    int bodiless = status == 204 || status == 304;
    int send_body = !head_only && !bodiless && body_len > 0;

    march_hpack_buf_t blk = { 0 };
    char tmp[256];
    int have_date = 0, rc = 0;
    if (march_hpack_encode_begin(&c->enc, &blk) != 0) goto nomem;
    {
        char st[4];
        snprintf(st, sizeof st, "%03d", status);
        if (march_hpack_encode_field(&c->enc, &blk, (const uint8_t *)":status", 7,
                                     (const uint8_t *)st, 3, MARCH_HPACK_INDEX) != 0) goto nomem;
    }
    for (size_t i = 0; i < nfields; i++) {
        size_t nl = fields[i].name_len;
        char *lname = nl <= sizeof tmp ? tmp : malloc(nl);
        if (!lname) goto nomem;
        for (size_t j = 0; j < nl; j++) {
            char ch = fields[i].name[j];
            lname[j] = (ch >= 'A' && ch <= 'Z') ? (char)(ch - 'A' + 'a') : ch;
        }
        const uint8_t *ln = (const uint8_t *)lname;
        /* Ours replaces the handler's content-length, except on a HEAD
         * answer, where it describes the GET the handler did not run. */
        int skip = connection_specific(ln, nl) || (!head_only && eq(ln, nl, "content-length"));
        if (eq(ln, nl, "date")) have_date = 1;
        int how = eq(ln, nl, "set-cookie") || eq(ln, nl, "authorization")
                  ? MARCH_HPACK_NEVER_INDEX : MARCH_HPACK_INDEX;
        int e = skip ? 0 : march_hpack_encode_field(&c->enc, &blk, ln, nl,
                    (const uint8_t *)fields[i].value, fields[i].value_len, how);
        if (lname != tmp) free(lname);
        if (e != 0) goto nomem;
    }
    if (!bodiless && !head_only) {
        char cl[24];
        int n = snprintf(cl, sizeof cl, "%zu", body_len);
        if (march_hpack_encode_field(&c->enc, &blk, (const uint8_t *)"content-length", 14,
                                     (const uint8_t *)cl, (size_t)n, MARCH_HPACK_INDEX) != 0)
            goto nomem;
    }
    if (!have_date) {
        char d[64];
        size_t n = http_date(d);
        if (march_hpack_encode_field(&c->enc, &blk, (const uint8_t *)"date", 4,
                                     (const uint8_t *)d, n, MARCH_HPACK_INDEX) != 0) goto nomem;
    }
    if (march_h2_write_headers(&c->out, s->id, blk.data, blk.len, !send_body,
                               c->peer_max_frame) != 0) goto nomem;
    march_hpack_buf_free(&blk);
    if (!send_body) { stream_sent_all(c, s); return 0; }
    s->out = malloc(body_len);
    if (!s->out) { oom(c); return -1; }
    memcpy(s->out, body, body_len);
    s->out_len = body_len;
    s->out_pos = 0;
    c->stream_pending += body_len;
    s->state = ST_SENDING;
    flush_stream(c, s);
    return rc;
nomem:
    march_hpack_buf_free(&blk);
    oom(c);
    return -1;
}

/* An answer the connection gives itself (400, 413, 431), before any handler. */
static void answer_early(march_h2_conn_t *c, h2_stream_t *s, int status) {
    const char *msg = status == 400 ? "Bad Request"
                    : status == 413 ? "Request Too Large"
                    : "Request Header Fields Too Large";
    march_h2_request_free(s->req);
    s->req = NULL;
    send_response(c, s, status, NULL, 0, (const uint8_t *)msg, strlen(msg), 0);
    control_queued(c);
}

int march_h2_conn_respond(march_h2_conn_t *c, uint32_t stream_id, int status,
                          const march_h2_field_t *fields, size_t nfields,
                          const uint8_t *body, size_t body_len, int head_only) {
    h2_stream_t *s = find_stream(c, stream_id);
    if (!s || !s->queued) return 0;
    if (s->reset || c->failed) { stream_remove(c, s); return 0; }
    s->queued = 0;
    return send_response(c, s, status, fields, nfields, body, body_len, head_only);
}

void march_h2_conn_reset(march_h2_conn_t *c, uint32_t stream_id, uint32_t code) {
    h2_stream_t *s = find_stream(c, stream_id);
    if (!s) return;
    if (!s->reset && !c->failed && march_h2_write_rst_stream(&c->out, stream_id, code) != 0) oom(c);
    stream_remove(c, s);
}

march_h2_request_t *march_h2_conn_next_request(march_h2_conn_t *c) {
    while (c->ready_head) {
        march_h2_request_t *r = c->ready_head;
        c->ready_head = r->next;
        if (!c->ready_head) c->ready_tail = NULL;
        r->next = NULL;
        h2_stream_t *s = find_stream(c, r->stream_id);
        if (s && !s->reset) return r;
        if (s) stream_remove(c, s);
        march_h2_request_free(r);
    }
    return NULL;
}

/* ── Input ───────────────────────────────────────────────────────────── */

/* The request on [s] is whole: hand it to the ready queue. */
static void complete_request(march_h2_conn_t *c, h2_stream_t *s) {
    s->end_stream_seen = 1;
    if (s->has_cl && s->content_length != s->body.len) {
        stream_error(c, s->id, MARCH_H2_PROTOCOL_ERROR);
        return;
    }
    march_h2_request_t *r = s->req;
    s->req = NULL;
    if (s->body.len > 0) {
        r->body_mem = s->body.data;
        r->body = s->body.data;
        r->body_len = s->body.len;
        s->body.data = NULL; s->body.len = s->body.cap = 0;
    }
    s->state = ST_WAITING;
    s->queued = 1;
    if (c->ready_tail) c->ready_tail->next = r;
    else c->ready_head = r;
    c->ready_tail = r;
}

/* A whole header block for [sid] is in c->hb.  It is decoded whatever
 * becomes of the stream: HPACK state is shared by the whole connection. */
static void process_header_block(march_h2_conn_t *c, uint32_t sid, int end_stream,
                                 uint32_t frame_error) {
    h2_stream_t *s = find_stream(c, sid);
    int is_new = sid > c->last_stream_id;
    hb_ctx_t x;
    memset(&x, 0, sizeof x);
    for (int k = 0; k < PS_N; k++) x.ps_off[k] = -1;
    x.trailers = !is_new;
    int rc = march_hpack_decode(&c->dec, c->hb.data, c->hb.len, c->cfg.max_header_list,
                                c->cfg.max_header_fields, hb_emit, &x);
    if (rc < 0 || x.nomem) {
        hb_ctx_free(&x);
        conn_error(c, rc == MARCH_HPACK_ERR_COMPRESSION ? MARCH_H2_COMPRESSION_ERROR
                                                        : MARCH_H2_INTERNAL_ERROR);
        return;
    }
    int over = rc == MARCH_HPACK_OVER_LIMIT;

    if (!is_new) {
        if (!s || s->state != ST_OPEN) {
            hb_ctx_free(&x);
            if (was_cut(c, sid)) return;
            /* After END_STREAM: half-closed (remote), a stream error; a
             * stream that is gone: closed, a connection error (§5.1). */
            if (s) stream_error(c, sid, MARCH_H2_STREAM_CLOSED);
            else   conn_error(c, MARCH_H2_STREAM_CLOSED);
            return;
        }
        s->progress_ms = clock_now(c);
        /* Trailers: checked, then dropped.  They must end the stream. */
        int bad = x.malformed || !end_stream || frame_error;
        hb_ctx_free(&x);
        if (bad) { stream_error(c, sid, frame_error ? frame_error : MARCH_H2_PROTOCOL_ERROR); return; }
        complete_request(c, s);
        return;
    }

    c->last_stream_id = sid;
    if (frame_error) { hb_ctx_free(&x); provoked_reset(c, sid, frame_error); return; }
    if (c->goaway_sent || c->goaway_recv || c->nstreams >= c->cfg.max_concurrent_streams) {
        hb_ctx_free(&x);
        provoked_reset(c, sid, MARCH_H2_REFUSED_STREAM);
        return;
    }
    s = calloc(1, sizeof *s);
    if (!s) { hb_ctx_free(&x); oom(c); return; }
    s->id = sid;
    s->state = ST_OPEN;
    s->send_window = c->peer_initial_window;
    s->recv_window = c->cfg.initial_window;
    s->progress_ms = clock_now(c);
    stream_link(c, s);
    earn(c, &c->priorities, 2);
    s->end_stream_seen = end_stream;

    if (x.malformed) { hb_ctx_free(&x); stream_error(c, sid, MARCH_H2_PROTOCOL_ERROR); return; }
    if (over) { hb_ctx_free(&x); answer_early(c, s, 431); return; }
    march_h2_request_t *r = NULL;
    int b = build_request(&x, sid, &r);
    s->has_cl = x.has_cl;
    s->content_length = x.cl;
    s->header_bytes = x.list_bytes;
    hb_ctx_free(&x);
    if (b == BUILD_NOMEM) { oom(c); return; }
    if (b == BUILD_MALFORMED) { stream_error(c, sid, MARCH_H2_PROTOCOL_ERROR); return; }
    if (b == BUILD_400) { answer_early(c, s, 400); return; }
    s->req = r;
    if (s->header_bytes > c->cfg.max_request_bytes ||
        (s->has_cl && s->content_length > c->cfg.max_request_bytes - s->header_bytes)) {
        answer_early(c, s, 413);
        return;
    }
    if (end_stream) complete_request(c, s);
}

/* The body budget: the connection receive window.  Credit comes back for
 * bytes the connection does not keep (padding, frames for streams it has
 * dropped) as they arrive, and for a body when its stream is gone: its
 * handler has answered, or it was reset.  A WINDOW_UPDATE goes out once
 * half the window is owed, or as soon as anything is owed while the
 * window is under half (a body that needs the rest must not wait on
 * credit nobody would send). */
static void give_back(march_h2_conn_t *c, size_t n) {
    if (c->freeing || c->failed) return;
    c->recv_unacked += (uint32_t)n;
    if (c->recv_unacked == 0) return;
    uint32_t half = c->cfg.connection_window / 2;
    if (c->recv_unacked < half && c->recv_window >= half) return;
    if (march_h2_write_window_update(&c->out, 0, c->recv_unacked) != 0) { oom(c); return; }
    c->recv_window += c->recv_unacked;
    c->recv_unacked = 0;
    control_queued(c);
}

/* A DATA frame for its stream.  Returns the bytes kept (owed back when the
 * stream goes); the rest of the frame's flow-controlled length is the
 * caller's to give back now. */
static size_t data_to_stream(march_h2_conn_t *c, const march_h2_frame_t *f, int rc, uint32_t err) {
    uint32_t sid = f->hdr.stream_id, flow = f->hdr.length;
    if (sid > c->last_stream_id) { conn_error(c, MARCH_H2_PROTOCOL_ERROR); return 0; }   /* idle */
    h2_stream_t *s = find_stream(c, sid);
    if ((!s || s->state != ST_OPEN) && was_cut(c, sid)) return 0;
    if (rc == MARCH_H2_FRAME_STREAM_ERROR) { stream_error(c, sid, err); return 0; }
    if (!s || s->state != ST_OPEN) { stream_error(c, sid, MARCH_H2_STREAM_CLOSED); return 0; }
    if (flow > s->recv_window) { stream_error(c, sid, MARCH_H2_FLOW_CONTROL_ERROR); return 0; }
    s->recv_window -= flow;
    s->recv_unacked += flow;
    s->progress_ms = clock_now(c);
    if (s->header_bytes + s->body.len + f->payload_len > c->cfg.max_request_bytes) {
        answer_early(c, s, 413);
        return 0;
    }
    if (buf_append(&s->body, f->payload, f->payload_len) != 0) { oom(c); return 0; }
    s->held += f->payload_len;
    size_t kept = f->payload_len;
    if (f->hdr.flags & MARCH_H2_FLAG_END_STREAM) { complete_request(c, s); return kept; }
    if (s->recv_unacked >= c->cfg.initial_window / 2) {
        if (march_h2_write_window_update(&c->out, sid, s->recv_unacked) != 0) { oom(c); return kept; }
        s->recv_window += s->recv_unacked;
        s->recv_unacked = 0;
        control_queued(c);
    }
    return kept;
}

static void on_data(march_h2_conn_t *c, const march_h2_frame_t *f, int rc, uint32_t err) {
    uint32_t flow = f->hdr.length;
    if (flow > c->recv_window) { conn_error(c, MARCH_H2_FLOW_CONTROL_ERROR); return; }
    c->recv_window -= flow;
    size_t kept = data_to_stream(c, f, rc, err);
    give_back(c, flow - kept);
}

static void on_settings(march_h2_conn_t *c, const march_h2_frame_t *f) {
    if (f->hdr.flags & MARCH_H2_FLAG_ACK) return;
    /* Each one can walk every stream (INITIAL_WINDOW_SIZE), so the count is
     * limited even when the peer reads our acks. */
    spend(c, &c->settings, c->cfg.max_settings);
    if (c->failed) return;
    size_t n = march_h2_settings_count(f);
    for (size_t i = 0; i < n; i++) {
        uint16_t id; uint32_t v;
        march_h2_setting_at(f, i, &id, &v);
        switch (id) {
        case MARCH_H2_SETTINGS_HEADER_TABLE_SIZE:
            march_hpack_encoder_set_max(&c->enc, v);
            break;
        case MARCH_H2_SETTINGS_INITIAL_WINDOW_SIZE: {
            int64_t delta = (int64_t)v - (int64_t)c->peer_initial_window;
            for (h2_stream_t *s = c->streams; s; s = s->next) {
                s->send_window += delta;
                if (s->send_window > MARCH_H2_MAX_WINDOW_SIZE) {
                    conn_error(c, MARCH_H2_FLOW_CONTROL_ERROR);
                    return;
                }
            }
            c->peer_initial_window = v;
            break;
        }
        case MARCH_H2_SETTINGS_MAX_FRAME_SIZE:
            c->peer_max_frame = v;
            break;
        default:
            break;
        }
    }
    if (march_h2_write_settings_ack(&c->out) != 0) { oom(c); return; }
    control_queued(c);
    if (c->failed) return;
    if (!c->got_settings) c->idle_since = clock_now(c);
    c->got_settings = 1;
    flush_all(c);
}

static void on_window_update(march_h2_conn_t *c, const march_h2_frame_t *f) {
    uint32_t sid = f->hdr.stream_id, inc = f->window_increment;
    if (inc < 128) {                     /* a window opened a few bytes at a time */
        spend(c, &c->tiny_updates, c->cfg.max_tiny_updates);
        if (c->failed) return;
    }
    if (sid == 0) {
        if (c->send_window + inc > MARCH_H2_MAX_WINDOW_SIZE) {
            conn_error(c, MARCH_H2_FLOW_CONTROL_ERROR);
            return;
        }
        c->send_window += inc;
        flush_all(c);
        return;
    }
    if (sid > c->last_stream_id) { conn_error(c, MARCH_H2_PROTOCOL_ERROR); return; }
    h2_stream_t *s = find_stream(c, sid);
    if (!s) return;                                  /* closed: ignored (§5.1) */
    if (s->send_window + inc > MARCH_H2_MAX_WINDOW_SIZE) {
        stream_error(c, sid, MARCH_H2_FLOW_CONTROL_ERROR);
        return;
    }
    s->send_window += inc;
    if (s->out) flush_stream(c, s);
}

static int hb_add(march_h2_conn_t *c, const march_h2_frame_t *f) {
    if (c->hb.len + f->payload_len > c->cfg.max_header_block) {
        conn_error(c, MARCH_H2_ENHANCE_YOUR_CALM);
        return -1;
    }
    if (buf_append(&c->hb, f->payload, f->payload_len) != 0) { oom(c); return -1; }
    return 0;
}

static void process_frame(march_h2_conn_t *c, const march_h2_frame_header_t *h,
                          const uint8_t *payload) {
    if (!c->got_settings && (h->type != MARCH_H2_SETTINGS || (h->flags & MARCH_H2_FLAG_ACK))) {
        conn_error(c, MARCH_H2_PROTOCOL_ERROR);          /* §3.4: SETTINGS comes first */
        return;
    }
    /* §6.2: a header block is a run of frames nothing may interrupt. */
    if (c->hb_stream && (h->type != MARCH_H2_CONTINUATION || h->stream_id != c->hb_stream)) {
        conn_error(c, MARCH_H2_PROTOCOL_ERROR);
        return;
    }
    march_h2_frame_t f;
    uint32_t err = 0;
    int rc = march_h2_parse_frame(h, payload, MARCH_H2_DEFAULT_MAX_FRAME_SIZE, &f, &err);
    /* Work for us that carries nothing: an empty frame that ends neither a
     * stream nor a header block, or an empty frame of an unknown type. */
    if ((rc == MARCH_H2_FRAME_IGNORE && h->length == 0) ||
        (rc == MARCH_H2_FRAME_OK && f.payload_len == 0 &&
         ((h->type == MARCH_H2_DATA && !(h->flags & MARCH_H2_FLAG_END_STREAM)) ||
          ((h->type == MARCH_H2_HEADERS || h->type == MARCH_H2_CONTINUATION)
           && !(h->flags & MARCH_H2_FLAG_END_HEADERS))))) {
        spend(c, &c->empties, c->cfg.max_empty);
        if (c->failed) return;
    }
    if (h->type == MARCH_H2_PRIORITY) {              /* a self-dependency counts too */
        spend(c, &c->priorities, c->cfg.max_priority);
        if (c->failed) return;
    }
    if (rc == MARCH_H2_FRAME_IGNORE) return;
    if (rc == MARCH_H2_FRAME_CONN_ERROR) { conn_error(c, err); return; }
    uint32_t sid = h->stream_id;
    if (rc == MARCH_H2_FRAME_STREAM_ERROR && h->type != MARCH_H2_HEADERS && h->type != MARCH_H2_DATA) {
        if (sid > c->last_stream_id && h->type != MARCH_H2_PRIORITY) {
            conn_error(c, MARCH_H2_PROTOCOL_ERROR);       /* a frame on an idle stream */
            return;
        }
        stream_error(c, sid, err);
        return;
    }
    switch (h->type) {
    case MARCH_H2_DATA:
        on_data(c, &f, rc, err);
        break;
    case MARCH_H2_HEADERS:
        if ((sid & 1) == 0) { conn_error(c, MARCH_H2_PROTOCOL_ERROR); return; }
        c->hb.len = 0;
        c->hb_continuations = 0;
        if (hb_add(c, &f) != 0) return;
        c->hb_end_stream = (h->flags & MARCH_H2_FLAG_END_STREAM) != 0;
        c->hb_error_code = rc == MARCH_H2_FRAME_STREAM_ERROR ? err : 0;
        if (h->flags & MARCH_H2_FLAG_END_HEADERS)
            process_header_block(c, sid, c->hb_end_stream, c->hb_error_code);
        else {
            c->hb_stream = sid;
            c->hb_started = clock_now(c);
        }
        break;
    case MARCH_H2_CONTINUATION:
        if (!c->hb_stream) { conn_error(c, MARCH_H2_PROTOCOL_ERROR); return; }
        if (++c->hb_continuations > c->cfg.max_continuations) {
            conn_error(c, MARCH_H2_ENHANCE_YOUR_CALM);
            return;
        }
        if (hb_add(c, &f) != 0) return;
        if (h->flags & MARCH_H2_FLAG_END_HEADERS) {
            c->hb_stream = 0;
            process_header_block(c, sid, c->hb_end_stream, c->hb_error_code);
        }
        break;
    case MARCH_H2_PRIORITY:
        break;                                      /* deprecated; checked, then ignored */
    case MARCH_H2_RST_STREAM: {
        if (sid > c->last_stream_id) { conn_error(c, MARCH_H2_PROTOCOL_ERROR); return; }
        spend(c, &c->resets, c->cfg.max_resets);
        if (c->failed) return;
        h2_stream_t *s = find_stream(c, sid);
        if (!s) break;
        if (s->queued) { s->reset = 1; drop_out(c, s); }
        else stream_remove(c, s);
        break;
    }
    case MARCH_H2_SETTINGS:
        on_settings(c, &f);
        break;
    case MARCH_H2_PUSH_PROMISE:
        conn_error(c, MARCH_H2_PROTOCOL_ERROR);        /* clients cannot push (§8.4) */
        break;
    case MARCH_H2_PING:
        if (h->flags & MARCH_H2_FLAG_ACK) break;
        if (march_h2_write_ping(&c->out, 1, f.payload) != 0) { oom(c); return; }
        control_queued(c);
        break;
    case MARCH_H2_GOAWAY:
        c->goaway_recv = 1;
        break;
    case MARCH_H2_WINDOW_UPDATE:
        on_window_update(c, &f);
        break;
    default:
        break;
    }
}

int march_h2_conn_feed(march_h2_conn_t *c, const uint8_t *buf, size_t len) {
    if (c->failed) return -1;
    while (c->preface_got < MARCH_H2_PREFACE_LEN && len > 0) {
        if (*buf != (uint8_t)MARCH_H2_PREFACE[c->preface_got]) {
            conn_error(c, MARCH_H2_PROTOCOL_ERROR);
            return -1;
        }
        c->preface_got++; buf++; len--;
    }
    if (len == 0) return 0;
    const uint8_t *p = buf;
    size_t n = len;
    if (c->in.len > 0) {
        if (buf_append(&c->in, buf, len) != 0) { oom(c); return -1; }
        p = c->in.data;
        n = c->in.len;
    }
    size_t off = 0;
    while (n - off >= MARCH_H2_FRAME_HEADER_LEN && !c->failed) {
        march_h2_frame_header_t h;
        march_h2_read_frame_header(p + off, &h);
        /* Never buffer a frame larger than we allow (§4.2). */
        if (h.length > MARCH_H2_DEFAULT_MAX_FRAME_SIZE) {
            conn_error(c, MARCH_H2_FRAME_SIZE_ERROR);
            break;
        }
        if (n - off < MARCH_H2_FRAME_HEADER_LEN + h.length) break;
        process_frame(c, &h, p + off + MARCH_H2_FRAME_HEADER_LEN);
        off += MARCH_H2_FRAME_HEADER_LEN + h.length;
    }
    if (c->failed) { c->in.len = 0; return -1; }
    size_t rest = n - off;
    if (p == c->in.data) {
        if (rest && off) memmove(c->in.data, c->in.data + off, rest);
        c->in.len = rest;
    } else if (rest) {
        if (buf_append(&c->in, p + off, rest) != 0) { oom(c); return -1; }
    }
    return 0;
}

/* ── Queued output and timers ────────────────────────────────────────── */

size_t march_h2_conn_queued(const march_h2_conn_t *c) {
    return (c->out.len - c->out_off) + c->stream_pending;
}

int march_h2_conn_output_full(const march_h2_conn_t *c, size_t extra) {
    return march_h2_conn_queued(c) + extra >= c->cfg.max_output;
}

/* Note output that has just started waiting (its send-progress clock
 * starts now) or has all gone. */
static size_t watch_output(march_h2_conn_t *c, int64_t now) {
    size_t q = march_h2_conn_queued(c);
    if (q == 0) c->send_waiting = 0;
    else if (!c->send_waiting) { c->send_waiting = 1; c->send_progress = now; }
    return q;
}

static int idle_timed(const march_h2_conn_t *c) {
    return c->cfg.idle_ms > 0 && c->nstreams == 0 && !c->ready_head
        && !c->goaway_sent && !c->goaway_recv;
}

int64_t march_h2_conn_deadline(march_h2_conn_t *c) {
    int64_t now = clock_now(c), d = 0;
#define AT(x) do { int64_t at_ = (x); if (d == 0 || at_ < d) d = at_; } while (0)
    const march_h2_config_t *k = &c->cfg;
    if (watch_output(c, now) && k->progress_ms) AT(c->send_progress + k->progress_ms);
    if (c->failed) return d;
    if (!c->got_settings) {
        if (k->header_ms) AT(c->created_ms + k->header_ms);
        return d;
    }
    if (c->hb_stream && k->header_ms) AT(c->hb_started + k->header_ms);
    if (k->progress_ms)
        for (h2_stream_t *s = c->streams; s; s = s->next)
            if (s->state == ST_OPEN) AT(s->progress_ms + k->progress_ms);
    if (idle_timed(c)) AT(c->idle_since + k->idle_ms);
#undef AT
    return d;
}

int march_h2_conn_tick(march_h2_conn_t *c) {
    int64_t now = clock_now(c);
    const march_h2_config_t *k = &c->cfg;
    int was_waiting = c->send_waiting;
    if (watch_output(c, now) && was_waiting && k->progress_ms
        && now >= c->send_progress + k->progress_ms)
        return 1;                                   /* the peer has stopped taking bytes */
    if (c->failed) return 0;
    if (!c->got_settings) {
        if (k->header_ms && now >= c->created_ms + k->header_ms) conn_error(c, MARCH_H2_NO_ERROR);
        return 0;
    }
    if (c->hb_stream && k->header_ms && now >= c->hb_started + k->header_ms) {
        conn_error(c, MARCH_H2_NO_ERROR);           /* HPACK state forbids dropping just the stream */
        return 0;
    }
    if (k->progress_ms) {
        h2_stream_t *s = c->streams;
        while (s && !c->failed) {
            h2_stream_t *next = s->next;
            if (s->state == ST_OPEN && now >= s->progress_ms + k->progress_ms)
                stream_error(c, s->id, MARCH_H2_CANCEL);
            s = next;
        }
    }
    if (idle_timed(c) && now >= c->idle_since + k->idle_ms)
        march_h2_conn_shutdown(c, MARCH_H2_NO_ERROR);
    return 0;
}
