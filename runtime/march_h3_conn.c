/* runtime/march_h3_conn.c — HTTP/3 server connection.  See march_h3_conn.h.
 *
 * nghttp3 knows frames, QPACK and which stream should send next.  The QUIC
 * engine copies what is written to it and keeps it until it is acknowledged,
 * so bytes it has taken are acknowledged to nghttp3 at once. */
#include "march_h3_conn.h"
#include "march_h2_fields.h"

#include <nghttp3/nghttp3.h>

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct h3_stream {
    struct h3_stream *next, *prev;   /* open order, oldest first */
    struct h3_stream *chain;
    int64_t  id;
    int      fed;            /* nghttp3 has been given some of it */
    int      uni;            /* the peer's control, QPACK or unknown stream */
    int      queued;         /* its request is in the ready queue or with a handler */
    int      submitted;      /* its response has been given to nghttp3 */
    int      headers_done;
    int      over;           /* headers past a limit: 431 */
    int      verdict;        /* BUILD_*, of its headers */
    int      kill;           /* reset it once nghttp3 is done with it */
    uint64_t kill_code;
    int      rd_done;        /* nothing more to read: ended, reset or stopped */
    int      wr_done;        /* nothing more to write: finished or reset */
    int      paused;         /* unread data, held back by max_bodies */
    march_h2_fields_t   x;   /* its header block, or trailers */
    march_h2_request_t *req; /* being received */
    march_hpack_buf_t   body;
    size_t   header_bytes;
    size_t   held;           /* body bytes counted in c->bodies */
    uint8_t *out;            /* the response body */
    size_t   out_len;
    int      out_given;
    size_t   out_left;       /* its part of c->out_pending */
    uint64_t progress;       /* when it was opened, or last moved */
} h3_stream_t;

#define H3_ID_BUCKETS 64u
#define H3_ID_BUCKET(id) (((uint64_t)(id) >> 2) & (H3_ID_BUCKETS - 1))

struct march_h3_conn {
    march_h3_config_t cfg;
    mq_conn_t    *q;
    nghttp3_conn *h;
    h3_stream_t  *first, *last;
    h3_stream_t  *by_id[H3_ID_BUCKETS];
    uint32_t      nreq;             /* request streams open */
    h3_stream_t  *cur;              /* the stream nghttp3 is reading */
    uint64_t      now;              /* while it is */
    int64_t       ctrl, qenc, qdec; /* our unidirectional streams, -1 until opened */
    int           bound;
    uint64_t      opened;           /* the highest request stream so far, as a count */
    size_t        bodies;           /* request body bytes held */
    size_t        out_pending;      /* response body bytes nghttp3 has not handed on */
    int           failed;           /* closed by us with an error, or out of memory */
    int           closed;           /* MQ_EV_CLOSED */
    int           stopping;         /* march_h3_conn_shutdown */
    uint64_t      idle_since;
    march_h2_request_t *ready_head, *ready_tail;
};

void march_h3_config_default(march_h3_config_t *cfg, size_t max_request_bytes) {
    memset(cfg, 0, sizeof *cfg);
    cfg->max_request_bytes = max_request_bytes;
    cfg->max_header_list = 65536;
    cfg->max_header_fields = 64;
    cfg->max_streams = 100;
    cfg->max_bodies = max_request_bytes;
    cfg->max_output = 4u << 20;
}

/* ── Streams ─────────────────────────────────────────────────────────── */

static h3_stream_t *find_stream(const march_h3_conn_t *c, int64_t id) {
    h3_stream_t *s = c->by_id[H3_ID_BUCKET(id)];
    while (s && s->id != id) s = s->chain;
    return s;
}

static void fail(march_h3_conn_t *c, uint64_t code, const char *why, uint64_t now) {
    if (c->failed || c->closed) return;
    c->failed = 1;
    mq_conn_close(c->q, code, why, strlen(why), now);
}
static void fail_nghttp3(march_h3_conn_t *c, int rv, uint64_t now) {
    fail(c, nghttp3_err_infer_quic_app_error_code(rv), nghttp3_strerror(rv), now);
}
static int over(const march_h3_conn_t *c) { return c->failed || c->closed; }

/* Tell nghttp3 which request ids a PRIORITY_UPDATE may name: it keeps a
 * priority for a stream that has not opened yet.  The engine enforces the
 * limit on the streams themselves.  Streams may open out of order, and the
 * limit must not go back. */
static void allow_ids(march_h3_conn_t *c, uint64_t opened) {
    if (opened < c->opened) return;
    c->opened = opened;
    nghttp3_conn_set_max_client_streams_bidi(c->h, opened + c->cfg.max_streams);
}

static h3_stream_t *stream_new(march_h3_conn_t *c, int64_t id, uint64_t now) {
    h3_stream_t *s = calloc(1, sizeof *s);
    if (!s) { fail(c, NGHTTP3_H3_INTERNAL_ERROR, "out of memory", now); return NULL; }
    s->id = id;
    s->uni = (id & 2) != 0;
    s->wr_done = s->uni;
    s->progress = now;
    march_h2_fields_init(&s->x, 0);
    s->prev = c->last;
    if (c->last) c->last->next = s; else c->first = s;
    c->last = s;
    s->chain = c->by_id[H3_ID_BUCKET(id)];
    c->by_id[H3_ID_BUCKET(id)] = s;
    if (!s->uni) {
        c->nreq++;
        allow_ids(c, (uint64_t)(id >> 2) + 1);
    }
    return s;
}

static void drop_body(march_h3_conn_t *c, h3_stream_t *s) {
    c->bodies -= s->held;
    s->held = 0;
}

static void stream_free(march_h3_conn_t *c, h3_stream_t *s, uint64_t now) {
    h3_stream_t **p = &c->by_id[H3_ID_BUCKET(s->id)];
    while (*p != s) p = &(*p)->chain;
    *p = s->chain;
    if (s->prev) s->prev->next = s->next; else c->first = s->next;
    if (s->next) s->next->prev = s->prev; else c->last = s->prev;
    drop_body(c, s);
    c->out_pending -= s->out_left;
    if (!s->uni && --c->nreq == 0) c->idle_since = now;
    march_h2_fields_free(&s->x);
    march_h2_request_free(s->req);
    march_hpack_buf_free(&s->body);
    free(s->out);
    free(s);
}

/* [s] is over in both directions: forget it here and in nghttp3.  One whose
 * request is with a handler stays, for the answer to find that it is gone. */
static void stream_settle(march_h3_conn_t *c, h3_stream_t *s, uint64_t code, uint64_t now) {
    if (!s->rd_done || !s->wr_done || over(c)) return;
    int rv = nghttp3_conn_close_stream(c->h, s->id, code);
    if (rv != 0 && rv != NGHTTP3_ERR_STREAM_NOT_FOUND) { fail_nghttp3(c, rv, now); return; }
    if (!s->queued) stream_free(c, s, now);
    else { drop_body(c, s); c->out_pending -= s->out_left; s->out_left = 0; }
}

/* End [s] now, both ways. */
static void cut(march_h3_conn_t *c, h3_stream_t *s, uint64_t code, uint64_t now) {
    if (over(c)) return;
    if (!s->rd_done) {
        s->rd_done = 1;
        mq_stream_stop(c->q, s->id, code);
        int rv = nghttp3_conn_shutdown_stream_read(c->h, s->id);
        if (rv != 0) { fail_nghttp3(c, rv, now); return; }
    }
    if (!s->wr_done) {
        s->wr_done = 1;
        mq_stream_reset(c->q, s->id, code);
    }
    stream_settle(c, s, code, now);
}

/* ── Output ──────────────────────────────────────────────────────────── */

/* Our three streams.  A peer that allows fewer yet is asked again on
 * MQ_EV_STREAMS. */
static void open_ours(march_h3_conn_t *c, uint64_t now) {
    int64_t *want[3] = { &c->ctrl, &c->qenc, &c->qdec };
    for (int i = 0; i < 3; i++)
        if (*want[i] < 0 && mq_stream_open(c->q, 1, want[i]) != MQ_OK) { *want[i] = -1; return; }
    if (c->bound) return;
    int rv = nghttp3_conn_bind_control_stream(c->h, c->ctrl);
    if (rv == 0) rv = nghttp3_conn_bind_qpack_streams(c->h, c->qenc, c->qdec);
    if (rv == 0 && c->stopping) rv = nghttp3_conn_shutdown(c->h);
    if (rv != 0) { fail_nghttp3(c, rv, now); return; }
    c->bound = 1;
}

/* Give QUIC what nghttp3 wants to send, as far as the send buffers go. */
static void flush(march_h3_conn_t *c, uint64_t now) {
    if (over(c)) return;
    if (!c->bound) open_ours(c, now);
    while (c->bound && !over(c)) {
        nghttp3_vec v[16];
        int64_t id = -1;
        int fin = 0;
        nghttp3_ssize n = nghttp3_conn_writev_stream(c->h, &id, &fin, v, 16);
        if (n < 0) { fail_nghttp3(c, (int)n, now); return; }
        if (id < 0) return;
        h3_stream_t *s = find_stream(c, id);
        size_t total = 0, all = 0;
        mq_rc rc = MQ_OK;
        uint64_t code = 0;
        for (nghttp3_ssize i = 0; i < n; i++) all += v[i].len;
        for (nghttp3_ssize i = 0; i < n && rc == MQ_OK; i++) {
            size_t took = 0;
            rc = mq_stream_write(c->q, id, v[i].base, v[i].len, &took, &code);
            total += took;
            if (took < v[i].len) break;
        }
        if (rc == MQ_NOMEM) { fail(c, NGHTTP3_H3_INTERNAL_ERROR, "out of memory", now); return; }
        if (rc != MQ_OK) {                 /* the peer wants no more of it */
            if (!s) { fail(c, NGHTTP3_H3_CLOSED_CRITICAL_STREAM, "a critical stream was stopped", now); return; }
            cut(c, s, NGHTTP3_H3_REQUEST_CANCELLED, now);
            continue;
        }
        int rv = nghttp3_conn_add_write_offset(c->h, id, total);
        if (rv == 0) rv = nghttp3_conn_add_ack_offset(c->h, id, total);
        if (rv != 0) { fail_nghttp3(c, rv, now); return; }
        if (s && total > 0) {
            s->progress = now;
            /* Frame headers count too, so this can reach 0 a little early. */
            size_t less = total < s->out_left ? total : s->out_left;
            s->out_left -= less;
            c->out_pending -= less;
        }
        if (total < all) { nghttp3_conn_block_stream(c->h, id); continue; }   /* until MQ_EV_WRITABLE */
        if (fin && s) {
            mq_stream_finish(c->q, id);
            s->wr_done = 1;
            c->out_pending -= s->out_left;
            s->out_left = 0;
            stream_settle(c, s, NGHTTP3_H3_NO_ERROR, now);
        }
    }
}

static nghttp3_ssize on_read_data(nghttp3_conn *h, int64_t id, nghttp3_vec *vec, size_t veccnt,
                                  uint32_t *pflags, void *ud, void *sud) {
    (void)h; (void)veccnt; (void)sud;
    h3_stream_t *s = find_stream(ud, id);
    *pflags |= NGHTTP3_DATA_FLAG_EOF;
    if (!s || s->out_given || s->out_len == 0) return 0;
    s->out_given = 1;
    vec[0].base = s->out;
    vec[0].len = s->out_len;
    return 1;
}

/* Submit a response on [s].  Its body is copied. */
static int submit(march_h3_conn_t *c, h3_stream_t *s, int status, const march_h2_field_t *fields,
                  size_t nfields, const uint8_t *body, size_t body_len, int head_only, uint64_t now) {
    static const char ise[] = "Internal Server Error";
    if (status < 200 || status > 999) status = status == 0 ? 200 : 500;
    if (march_h2_fields_bad(fields, nfields)) {
        fprintf(stderr, "march: http3: a response header holds CR, LF or NUL; answered 500\n");
        status = 500; fields = NULL; nfields = 0;
        body = (const uint8_t *)ise; body_len = sizeof ise - 1;
    }
    int bodiless = status == 204 || status == 304;
    int send_body = !head_only && !bodiless && body_len > 0;
    size_t names = 0;
    for (size_t i = 0; i < nfields; i++) names += fields[i].name_len;
    nghttp3_nv *nv = malloc((nfields + 3) * sizeof *nv + names + 1);
    if (!nv) goto nomem;
    char *lower = (char *)(nv + nfields + 3);
    size_t k = 0;
    int have_date = 0;
    char st[4], cl[24];
#define NV(n, nl, v, vl, fl) (nv[k++] = (nghttp3_nv){ (const uint8_t *)(n), (const uint8_t *)(v), nl, vl, fl })
    snprintf(st, sizeof st, "%03d", status);
    NV(":status", 7, st, 3, NGHTTP3_NV_FLAG_NONE);
    for (size_t i = 0; i < nfields; i++) {
        const march_h2_field_t *f = &fields[i];
        int kind = march_h2_resp_field_kind(f, head_only);
        if (kind == RF_DROP) continue;
        if (kind == RF_DATE) have_date = 1;
        for (size_t j = 0; j < f->name_len; j++) {
            char ch = f->name[j];
            lower[j] = ch >= 'A' && ch <= 'Z' ? (char)(ch - 'A' + 'a') : ch;
        }
        NV(lower, f->name_len, f->value, f->value_len,
           kind == RF_SECRET ? NGHTTP3_NV_FLAG_NEVER_INDEX : NGHTTP3_NV_FLAG_NONE);
        lower += f->name_len;
    }
    if (!have_date) {
        size_t n;
        const char *d = march_http_date(&n);
        NV("date", 4, d, n, NGHTTP3_NV_FLAG_NONE);
    }
    if (!bodiless && !head_only) {
        int n = snprintf(cl, sizeof cl, "%zu", body_len);
        NV("content-length", 14, cl, (size_t)n, NGHTTP3_NV_FLAG_NONE);
    }
#undef NV
    if (send_body) {
        s->out = malloc(body_len);
        if (!s->out) { free(nv); goto nomem; }
        memcpy(s->out, body, body_len);
        s->out_len = s->out_left = body_len;
        c->out_pending += body_len;
    }
    s->submitted = 1;
    s->progress = now;
    nghttp3_data_reader dr = { on_read_data };
    int rv = nghttp3_conn_submit_response(c->h, s->id, nv, k, send_body ? &dr : NULL);
    free(nv);
    if (rv != 0) { fail_nghttp3(c, rv, now); return -1; }
    return 0;
nomem:
    fail(c, NGHTTP3_H3_INTERNAL_ERROR, "out of memory", now);
    return -1;
}

/* An answer the connection gives itself, before any handler; the rest of the
 * request is not wanted. */
static void answer_early(march_h3_conn_t *c, h3_stream_t *s, int status, uint64_t now) {
    const char *msg = status == 400 ? "Bad Request"
                    : status == 413 ? "Request Too Large"
                    : "Request Header Fields Too Large";
    march_h2_request_free(s->req);
    s->req = NULL;
    drop_body(c, s);
    march_hpack_buf_free(&s->body);
    if (submit(c, s, status, NULL, 0, (const uint8_t *)msg, strlen(msg), 0, now) != 0) return;
    if (s->rd_done) return;
    s->rd_done = 1;
    mq_stream_stop(c->q, s->id, NGHTTP3_H3_NO_ERROR);
    int rv = nghttp3_conn_shutdown_stream_read(c->h, s->id);
    if (rv != 0) fail_nghttp3(c, rv, now);
}

int march_h3_conn_respond(march_h3_conn_t *c, uint64_t stream_id, int status,
                          const march_h2_field_t *fields, size_t nfields,
                          const uint8_t *body, size_t body_len, int head_only, uint64_t now) {
    h3_stream_t *s = find_stream(c, (int64_t)stream_id);
    if (!s || !s->queued) return 0;
    s->queued = 0;
    drop_body(c, s);                       /* its handler has finished with it */
    if (over(c) || s->wr_done) { stream_free(c, s, now); return 0; }
    int rc = submit(c, s, status, fields, nfields, body, body_len, head_only, now);
    flush(c, now);
    return rc;
}

void march_h3_conn_reset(march_h3_conn_t *c, uint64_t stream_id, uint64_t now) {
    h3_stream_t *s = find_stream(c, (int64_t)stream_id);
    if (!s) return;
    int was_done = s->rd_done && s->wr_done;
    s->queued = 0;
    if (was_done || over(c)) stream_free(c, s, now);
    else cut(c, s, NGHTTP3_H3_INTERNAL_ERROR, now);
}

/* ── Input ───────────────────────────────────────────────────────────── */

#define CUR march_h3_conn_t *c = ud; h3_stream_t *s = c->cur; \
    (void)h; (void)sud; if (!s || s->id != id) return NGHTTP3_ERR_CALLBACK_FAILURE

static int on_begin_headers(nghttp3_conn *h, int64_t id, void *ud, void *sud) {
    CUR;
    march_h2_fields_free(&s->x);
    march_h2_fields_init(&s->x, s->headers_done);
    return 0;
}
static int on_header(nghttp3_conn *h, int64_t id, int32_t token, nghttp3_rcbuf *name,
                     nghttp3_rcbuf *value, uint8_t flags, void *ud, void *sud) {
    (void)token;
    CUR;
    nghttp3_vec n = nghttp3_rcbuf_get_buf(name), v = nghttp3_rcbuf_get_buf(value);
    if (s->over) return 0;
    if (s->x.list_bytes + n.len + v.len + 32 > c->cfg.max_header_list
        || s->x.nf >= c->cfg.max_header_fields) { s->over = 1; return 0; }
    march_h2_fields_emit(&s->x, n.base, n.len, v.base, v.len, flags & NGHTTP3_NV_FLAG_NEVER_INDEX);
    return 0;
}
static int on_end_headers(nghttp3_conn *h, int64_t id, int fin, void *ud, void *sud) {
    (void)fin;
    CUR;
    s->headers_done = 1;
    s->progress = c->now;
    if (!s->over) {
        s->verdict = s->x.nomem ? BUILD_NOMEM : s->x.malformed ? BUILD_MALFORMED
                   : march_h2_fields_request(&s->x, (uint64_t)id, &s->req);
        if (s->req)
            s->header_bytes = s->req->shared->list_bytes + s->req->path_len;
    }
    march_h2_fields_free(&s->x);
    march_h2_fields_init(&s->x, 1);
    return 0;
}
/* Trailers are checked, then dropped, as in HTTP/2. */
static int on_end_trailers(nghttp3_conn *h, int64_t id, int fin, void *ud, void *sud) {
    (void)fin;
    CUR;
    if (s->x.nomem) s->verdict = BUILD_NOMEM;
    else if (s->x.malformed) s->verdict = BUILD_MALFORMED;
    march_h2_fields_free(&s->x);
    march_h2_fields_init(&s->x, 1);
    return 0;
}
static int on_data(nghttp3_conn *h, int64_t id, const uint8_t *p, size_t n, void *ud, void *sud) {
    CUR;
    if (!s->req || s->over) return 0;
    if (s->header_bytes + s->body.len + n > c->cfg.max_request_bytes) { s->over = 2; return 0; }
    if (march_hpack_buf_reserve(&s->body, n) != 0) return NGHTTP3_ERR_CALLBACK_FAILURE;
    memcpy(s->body.data + s->body.len, p, n);
    s->body.len += n;
    s->held += n;
    c->bodies += n;
    return 0;
}
static int on_end_stream(nghttp3_conn *h, int64_t id, void *ud, void *sud) {
    CUR;
    s->rd_done = 1;
    return 0;
}
/* nghttp3 gives up on a stream: an unknown kind, or a request after GOAWAY. */
static int on_stop_sending(nghttp3_conn *h, int64_t id, uint64_t code, void *ud, void *sud) {
    (void)h; (void)sud;
    march_h3_conn_t *c = ud;
    h3_stream_t *s = find_stream(c, id);
    if (s) { s->kill = 1; s->kill_code = code; }
    return 0;
}

/* What the bytes just read made of [s]. */
static void after_read(march_h3_conn_t *c, h3_stream_t *s, uint64_t now) {
    if (s->uni) {
        if (s->kill) cut(c, s, s->kill_code, now);
        else if (s->rd_done) stream_settle(c, s, NGHTTP3_H3_NO_ERROR, now);
        return;
    }
    if (s->kill) { cut(c, s, s->kill_code, now); return; }
    if (s->queued || s->submitted) return;
    if (s->verdict == BUILD_NOMEM) { fail(c, NGHTTP3_H3_INTERNAL_ERROR, "out of memory", now); return; }
    if (s->verdict == BUILD_MALFORMED) { cut(c, s, NGHTTP3_H3_MESSAGE_ERROR, now); return; }
    if (s->verdict == BUILD_400) { answer_early(c, s, 400, now); return; }
    if (s->over) { answer_early(c, s, s->over == 2 ? 413 : 431, now); return; }
    if (!s->req) {
        if (s->rd_done) cut(c, s, NGHTTP3_H3_REQUEST_INCOMPLETE, now);
        return;
    }
    const march_h2_head_t *hd = s->req->shared;
    if (s->header_bytes > c->cfg.max_request_bytes
        || (hd->has_cl && hd->content_length > c->cfg.max_request_bytes - s->header_bytes)) {
        answer_early(c, s, 413, now);
        return;
    }
    if (!s->rd_done) return;
    if (hd->has_cl && hd->content_length != s->body.len) { cut(c, s, NGHTTP3_H3_MESSAGE_ERROR, now); return; }
    march_h2_request_t *r = s->req;
    s->req = NULL;
    if (s->body.len > 0) {
        r->body_mem = s->body.data;
        r->body = s->body.data;
        r->body_len = s->body.len;
        s->body.data = NULL; s->body.len = s->body.cap = 0;
    }
    s->queued = 1;
    if (c->ready_tail) c->ready_tail->next = r; else c->ready_head = r;
    c->ready_tail = r;
}

/* The oldest request whose body is still arriving: it is always read, so that
 * bodies waiting for each other's memory cannot stop them all. */
static int is_oldest_upload(const march_h3_conn_t *c, const h3_stream_t *s) {
    for (const h3_stream_t *t = c->first; t; t = t->next)
        if (!t->uni && !t->rd_done) return t == s;
    return 0;
}

static void read_stream(march_h3_conn_t *c, h3_stream_t *s, uint64_t now) {
    uint8_t buf[16384];
    int64_t id = s->id;
    s->paused = 0;
    /* [s] may be freed by what it read, so look it up each time. */
    while (!over(c) && (s = find_stream(c, id)) && !s->rd_done) {
        if (!s->uni && c->bodies >= c->cfg.max_bodies && !is_oldest_upload(c, s)) { s->paused = 1; return; }
        size_t got = 0;
        uint64_t code = 0;
        mq_rc rc = mq_stream_read(c->q, id, buf, sizeof buf, &got, &code);
        if (rc == MQ_AGAIN) return;
        if (rc == MQ_RESET || rc == MQ_CLOSED) {
            s->rd_done = 1;
            if (s->uni) { stream_settle(c, s, code, now); return; }   /* an error if it was critical */
            cut(c, s, NGHTTP3_H3_REQUEST_CANCELLED, now);
            return;
        }
        int fin = rc == MQ_FIN;
        if (fin && got == 0 && !s->fed && !s->uni) {
            /* Nothing was asked.  nghttp3 would end the connection for it. */
            s->rd_done = 1;
            cut(c, s, NGHTTP3_H3_REQUEST_INCOMPLETE, now);
            return;
        }
        s->fed = 1;
        if (s->headers_done) s->progress = now;   /* until then the clock runs from the start */
        c->cur = s;
        c->now = now;
        nghttp3_ssize n = nghttp3_conn_read_stream2(c->h, id, buf, got, fin, now);
        c->cur = NULL;
        if (n < 0) { fail_nghttp3(c, (int)n, now); return; }
        if (fin) s->rd_done = 1;
        after_read(c, s, now);
    }
}

static void read_paused(march_h3_conn_t *c, uint64_t now) {
    for (h3_stream_t *s = c->first; s && !over(c); ) {
        h3_stream_t *next = s->next;
        if (s->paused && (c->bodies < c->cfg.max_bodies || is_oldest_upload(c, s))) read_stream(c, s, now);
        s = next;
    }
}

void march_h3_conn_run(march_h3_conn_t *c, uint64_t now) {
    mq_event_t ev;
    while (mq_conn_event(c->q, &ev)) {
        h3_stream_t *s = ev.stream >= 0 ? find_stream(c, ev.stream) : NULL;
        if (ev.kind == MQ_EV_CLOSED) { c->closed = 1; break; }
        if (c->failed) continue;
        switch (ev.kind) {
        case MQ_EV_OPENED:   if (!s) stream_new(c, ev.stream, now); break;
        case MQ_EV_READABLE: if (s) read_stream(c, s, now); break;
        case MQ_EV_WRITABLE: {
            int rv = nghttp3_conn_unblock_stream(c->h, ev.stream);
            if (rv != 0) fail_nghttp3(c, rv, now);
            break;
        }
        case MQ_EV_STOPPED:
            if (s && !s->uni) cut(c, s, NGHTTP3_H3_REQUEST_CANCELLED, now);
            else if (ev.stream == c->ctrl || ev.stream == c->qenc || ev.stream == c->qdec)
                fail(c, NGHTTP3_H3_CLOSED_CRITICAL_STREAM, "a critical stream was stopped", now);
            break;
        default: break;                     /* CONNECTED; STREAMS: flush opens what it can */
        }
    }
    read_paused(c, now);
    flush(c, now);
}

march_h2_request_t *march_h3_conn_next_request(march_h3_conn_t *c) {
    while (c->ready_head) {
        march_h2_request_t *r = c->ready_head;
        c->ready_head = r->next;
        if (!c->ready_head) c->ready_tail = NULL;
        r->next = NULL;
        h3_stream_t *s = find_stream(c, (int64_t)r->stream_id);
        if (s && !s->wr_done && !over(c)) return r;
        if (s) stream_free(c, s, s->progress);
        march_h2_request_free(r);
    }
    return NULL;
}

/* ── The connection ──────────────────────────────────────────────────── */

march_h3_conn_t *march_h3_conn_new(const march_h3_config_t *cfg, mq_conn_t *q, uint64_t now) {
    march_h3_conn_t *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->cfg = *cfg;
    c->q = q;
    c->ctrl = c->qenc = c->qdec = -1;
    c->idle_since = now;
    nghttp3_callbacks cb = {
        .recv_data = on_data,
        .begin_headers = on_begin_headers, .recv_header = on_header, .end_headers = on_end_headers,
        .begin_trailers = on_begin_headers, .recv_trailer = on_header, .end_trailers = on_end_trailers,
        .stop_sending = on_stop_sending, .reset_stream = on_stop_sending,
        .end_stream = on_end_stream,
    };
    nghttp3_settings st;
    nghttp3_settings_default(&st);
    st.max_field_section_size = 4 * (uint64_t)cfg->max_header_list;
    st.qpack_max_dtable_capacity = 4096;
    st.qpack_encoder_max_dtable_capacity = 4096;
    st.qpack_blocked_streams = 0;
    if (nghttp3_conn_server_new(&c->h, &cb, &st, nghttp3_mem_default(), c) != 0) { free(c); return NULL; }
    allow_ids(c, 0);
    open_ours(c, now);
    return c;
}

void march_h3_conn_free(march_h3_conn_t *c) {
    if (!c) return;
    while (c->ready_head) {
        march_h2_request_t *r = c->ready_head;
        c->ready_head = r->next;
        march_h2_request_free(r);
    }
    while (c->first) stream_free(c, c->first, 0);
    nghttp3_conn_del(c->h);
    free(c);
}

void march_h3_conn_shutdown(march_h3_conn_t *c, uint64_t now) {
    if (c->stopping || over(c)) return;
    c->stopping = 1;
    if (c->nreq == 0) c->idle_since = now;
    if (c->bound) {
        int rv = nghttp3_conn_shutdown(c->h);
        if (rv != 0) { fail_nghttp3(c, rv, now); return; }
    }
    flush(c, now);
}

int march_h3_conn_done(march_h3_conn_t *c, uint64_t now) {
    if (over(c)) return 1;
    if (!c->stopping || c->nreq > 0) return 0;
    /* What is left open in QUIC: our streams, the peer's, and responses the
     * peer has not acknowledged, which closing would lose. */
    size_t standing = (size_t)(c->ctrl >= 0) + (size_t)(c->qenc >= 0) + (size_t)(c->qdec >= 0);
    for (const h3_stream_t *s = c->first; s; s = s->next) standing++;
    if (mq_conn_streams(c->q) > standing) return 0;
    fail(c, NGHTTP3_H3_NO_ERROR, "", now);
    return 1;
}

uint32_t march_h3_conn_open_streams(const march_h3_conn_t *c) { return c->nreq; }

int march_h3_conn_output_full(const march_h3_conn_t *c) { return c->out_pending >= c->cfg.max_output; }

/* ── Timeouts ────────────────────────────────────────────────────────── */

/* When [s] has waited too long, or MQ_NEVER.  A request with its handler has
 * no deadline, nor has one held back by max_bodies: the wait is ours. */
static uint64_t stream_due(const march_h3_conn_t *c, const h3_stream_t *s) {
    if (s->uni || s->queued || s->paused) return MQ_NEVER;
    uint64_t t = s->headers_done || s->submitted ? c->cfg.progress_ns : c->cfg.header_ns;
    return t ? s->progress + t : MQ_NEVER;
}

uint64_t march_h3_conn_deadline(const march_h3_conn_t *c) {
    if (over(c)) return MQ_NEVER;
    if (c->nreq == 0) {
        /* Stopping: the peer still has to take the last responses. */
        uint64_t t = c->stopping ? c->cfg.progress_ns : c->cfg.idle_ns;
        return t ? c->idle_since + t : MQ_NEVER;
    }
    uint64_t d = MQ_NEVER;
    for (const h3_stream_t *s = c->first; s; s = s->next) {
        uint64_t t = stream_due(c, s);
        if (t < d) d = t;
    }
    return d;
}

void march_h3_conn_tick(march_h3_conn_t *c, uint64_t now) {
    if (over(c)) return;
    if (c->nreq == 0) {
        if (march_h3_conn_deadline(c) > now) return;
        if (c->stopping) fail(c, NGHTTP3_H3_NO_ERROR, "", now);
        else march_h3_conn_shutdown(c, now);
        return;
    }
    for (h3_stream_t *s = c->first; s && !over(c); ) {
        h3_stream_t *next = s->next;
        if (stream_due(c, s) <= now) cut(c, s, NGHTTP3_H3_REQUEST_CANCELLED, now);
        s = next;
    }
    read_paused(c, now);
    flush(c, now);
}
