/* runtime/march_quic_engine.c — see march_quic_engine.h. */
#include "march_quic_engine.h"

#include <assert.h>
#include <netinet/in.h>
#include <ngtcp2/ngtcp2.h>
#include <ngtcp2/ngtcp2_crypto.h>
#include <ngtcp2/ngtcp2_crypto_ossl.h>
#include <openssl/err.h>
#include <openssl/rand.h>
#include <stdlib.h>
#include <string.h>

#define CID_LEN 16
#define TOKEN_KEY (NGTCP2_MAX_CIDLEN + 1) /* a length no ID has: see token_key */
#define OUT_MAX 64               /* answers waiting that belong to no connection */
#define STRIKE_WINDOW (1000 * MQ_MS)
#define CHUNK_MIN 1024
#define CHUNK_MAX 16384
#define RESET_MAX_LEN 42         /* a stateless reset: short, like a small packet */
#define CAP_POLL (10 * MQ_MS)
#define NO_APPLICATION_PROTOCOL 120 /* the TLS alert */

/* ── Types ────────────────────────────────────────────────────────────── */

typedef struct chunk {
    struct chunk *next;
    size_t start, len, cap;      /* data[start .. len) is live */
    uint8_t data[];
} chunk;
typedef struct { chunk *head, *tail; size_t held; /* capacity, charged to the endpoint */ } bytes;

typedef struct stream {
    struct stream *hnext;                 /* the connection's table */
    struct stream *dprev, *dnext;         /* streams with an event */
    struct stream *sprev, *snext;         /* streams with something to send */
    int64_t id;
    void *user;
    /* sending: chunks hold [acked rounded down, queued); [sent] of them went to ngtcp2 */
    bytes out;
    chunk *next_chunk; size_t next_off;   /* the first unsent byte */
    uint64_t queued, sent, acked;
    /* receiving */
    bytes in;
    uint64_t unread;
    uint64_t rx_code, tx_code;
    unsigned dirty : 1, sending : 1, blocked : 1;
    unsigned ev_opened : 1, ev_readable : 1, ev_writable : 1, ev_stopped : 1;
    unsigned fin_wanted : 1, fin_sent : 1, want_writable : 1, stopped : 1;
    unsigned rx_fin : 1, rx_reset : 1;
    unsigned tx_done : 1, rx_done : 1;    /* the host has ended this side */
    unsigned gone : 1;                    /* ngtcp2 has closed it */
    unsigned kept : 1;                    /* outlives the connection: see streams_end */
} stream;

typedef struct cid_entry {
    struct cid_entry *hnext, *cnext;
    mq_conn_t *conn;
    uint8_t len, data[TOKEN_KEY];
} cid_entry;

typedef struct { uint32_t used; uint64_t since; } allowance;

struct mq_conn {
    mq_endpoint_t *ep;
    mq_conn_t *prev, *next;               /* all connections */
    mq_conn_t *anext;                     /* waiting for mq_accept */
    cid_entry *cids;
    ngtcp2_conn *q;
    SSL *ssl;
    ngtcp2_crypto_ossl_ctx *octx;
    ngtcp2_crypto_conn_ref ref;
    uint64_t now;                         /* of the call in progress */
    uint64_t deadline; size_t hidx;       /* the endpoint's heap; hidx 0: not in it */
    void *user;
    stream **table; size_t nbuckets, nstreams;
    stream *dirty_head, *dirty_tail, *send_head, *send_tail;
    allowance resets, paths;
    size_t out_held;                      /* the streams' out.held together */
    size_t burst;                         /* bytes written since the pacer was told */
    mq_path_t path;                       /* once closed: where the close went */
    uint8_t *close_pkt; size_t close_len;
    uint64_t linger_until; uint32_t late;
    mq_close_kind why; uint64_t code; char reason[256];
    unsigned server : 1, half_open : 1, hs_done : 1, no_alpn : 1, got_reset : 1;
    /* The driver's alone, so not in a word that a writer changes: in the accept
     * list; given to the host; freed by the host, and lingering. */
    uint8_t listed, accepted, host_done;
    unsigned send_close : 1, cap_blocked : 1, want_streams : 1;
    unsigned ev_connected : 1, ev_streams : 1, ev_closed : 1;
};

typedef struct out_dgram { struct out_dgram *next; mq_path_t path; size_t n; uint8_t data[]; } out_dgram;
typedef struct early { struct early *next; ngtcp2_cid dcid; mq_path_t path; uint64_t until; size_t n; uint8_t data[]; } early;

struct mq_endpoint {
    mq_config_t cfg;
    uint8_t hash_key[16];
    mq_conn_t *conns, *accept_head, *accept_tail;
    cid_entry **cids; size_t cid_buckets, ncids;
    mq_conn_t **heap; size_t nheap, heap_cap;     /* 1-based */
    out_dgram *out_head, *out_tail; uint32_t nout;
    early *early; uint32_t nearly;
    uint32_t nconns, half_open, ncap;
    int refusing;                         /* mq_endpoint_refuse */
    allowance strikes;                    /* connections that failed before their handshake was done */
    uint64_t cap_next;
    size_t buffered;
    uint64_t retries, dropped, stateless_resets, ids_issued, elsewhere;
};

static void lock(mq_endpoint_t *ep)   { if (ep->cfg.lock) ep->cfg.lock(ep->cfg.ud); }
static void unlock(mq_endpoint_t *ep) { if (ep->cfg.unlock) ep->cfg.unlock(ep->cfg.ud); }
/* Only the host's connections have a lock: nobody else knows of the others. */
static int  owned(const mq_conn_t *c) { return c->accepted && !c->host_done; }
static void conn_lock(mq_conn_t *c)   { if (owned(c) && c->ep->cfg.conn_lock) c->ep->cfg.conn_lock(c->ep->cfg.ud, c); }
static void conn_unlock(mq_conn_t *c) { if (owned(c) && c->ep->cfg.conn_unlock) c->ep->cfg.conn_unlock(c->ep->cfg.ud, c); }

/* The time for work on [c], under its lock.  A thread that read the clock and
 * then waited for the lock is behind one that did not; ngtcp2 must not see
 * time go back. */
static uint64_t at(mq_conn_t *c, uint64_t now) {
    if (now > c->now) c->now = now;
    return c->now;
}

/* One more event in this window?  0: over the limit. */
static int allow(allowance *a, uint32_t max, uint64_t window, uint64_t now) {
    if (now - a->since >= window) { a->since = now; a->used = 0; }
    return ++a->used <= max;
}

/* ── Byte queues, charged to the endpoint ─────────────────────────────── */

static void charge(mq_endpoint_t *ep, size_t n)   { lock(ep); ep->buffered += n; unlock(ep); }
static void uncharge(mq_endpoint_t *ep, size_t n) {
    if (!n) return;
    lock(ep); assert(ep->buffered >= n); ep->buffered -= n; unlock(ep);
}

/* Append, never moving bytes already there.  -1: out of memory, with whatever
 * fitted appended; *added says how much. */
static int bytes_add(mq_endpoint_t *ep, bytes *b, const uint8_t *p, size_t n, size_t *added) {
    *added = 0;
    while (n > 0) {
        chunk *t = b->tail;
        if (!t || t->len == t->cap) {
            size_t cap = n < CHUNK_MIN ? CHUNK_MIN : n > CHUNK_MAX ? CHUNK_MAX : n;
            if (!(t = malloc(sizeof *t + cap))) return -1;
            t->next = NULL; t->start = t->len = 0; t->cap = cap;
            if (b->tail) b->tail->next = t; else b->head = t;
            b->tail = t;
            b->held += cap;
            charge(ep, cap);
        }
        size_t k = t->cap - t->len < n ? t->cap - t->len : n;
        memcpy(t->data + t->len, p, k);
        t->len += k; p += k; n -= k; *added += k;
    }
    return 0;
}
static void bytes_pop(mq_endpoint_t *ep, bytes *b) {
    chunk *h = b->head;
    if (!(b->head = h->next)) b->tail = NULL;
    b->held -= h->cap;
    uncharge(ep, h->cap);
    free(h);
}
static void bytes_clear(mq_endpoint_t *ep, bytes *b) { while (b->head) bytes_pop(ep, b); }
static void out_clear(mq_conn_t *c, stream *s) { c->out_held -= s->out.held; bytes_clear(c->ep, &s->out); }

/* ── The ID table ─────────────────────────────────────────────────────── */

/* SipHash-1-3.  Clients choose the first ID we see, so the hash is keyed. */
static uint64_t cid_hash(const uint8_t key[16], const uint8_t *p, size_t n) {
#define ROT(x, b) (((x) << (b)) | ((x) >> (64 - (b))))
#define ROUND do { v0 += v1; v1 = ROT(v1, 13) ^ v0; v0 = ROT(v0, 32); v2 += v3; v3 = ROT(v3, 16) ^ v2; \
                   v0 += v3; v3 = ROT(v3, 21) ^ v0; v2 += v1; v1 = ROT(v1, 17) ^ v2; v2 = ROT(v2, 32); } while (0)
    uint64_t k0, k1, m, last = (uint64_t)n << 56;
    memcpy(&k0, key, 8); memcpy(&k1, key + 8, 8);
    uint64_t v0 = k0 ^ 0x736f6d6570736575u, v1 = k1 ^ 0x646f72616e646f6du,
             v2 = k0 ^ 0x6c7967656e657261u, v3 = k1 ^ 0x7465646279746573u;
    for (; n >= 8; p += 8, n -= 8) { memcpy(&m, p, 8); v3 ^= m; ROUND; v0 ^= m; }
    for (size_t i = 0; i < n; i++) last |= (uint64_t)p[i] << (8 * i);
    v3 ^= last; ROUND; v0 ^= last; v2 ^= 0xff; ROUND; ROUND; ROUND;
    return v0 ^ v1 ^ v2 ^ v3;
#undef ROUND
#undef ROT
}
static cid_entry **cid_slot(mq_endpoint_t *ep, const uint8_t *p, size_t n) {
    cid_entry **e = &ep->cids[cid_hash(ep->hash_key, p, n) & (ep->cid_buckets - 1)];
    while (*e && !((*e)->len == n && memcmp((*e)->data, p, n) == 0)) e = &(*e)->hnext;
    return e;
}
static mq_conn_t *cid_find(mq_endpoint_t *ep, const uint8_t *p, size_t n) {
    lock(ep);
    cid_entry *e = *cid_slot(ep, p, n);
    mq_conn_t *c = e ? e->conn : NULL;
    unlock(ep);
    return c;
}
static void cid_grow(mq_endpoint_t *ep) { /* under the lock; staying small is not an error */
    size_t old = ep->cid_buckets;
    cid_entry **was = ep->cids, **t = calloc(old * 2, sizeof *t);
    if (!t) return;
    ep->cids = t; ep->cid_buckets = old * 2;
    for (size_t i = 0; i < old; i++)
        for (cid_entry *e = was[i], *nx; e; e = nx) {
            nx = e->hnext;
            cid_entry **s = &t[cid_hash(ep->hash_key, e->data, e->len) & (old * 2 - 1)];
            e->hnext = *s; *s = e;
        }
    free(was);
}
static int key_add(mq_conn_t *c, const uint8_t *p, size_t n) { /* -1: taken, or out of memory */
    mq_endpoint_t *ep = c->ep;
    cid_entry *e = malloc(sizeof *e);
    if (!e) return -1;
    e->conn = c; e->len = (uint8_t)n; e->hnext = NULL;
    memcpy(e->data, p, n);
    lock(ep);
    if (ep->ncids >= ep->cid_buckets) cid_grow(ep);
    cid_entry **s = cid_slot(ep, e->data, e->len);
    int taken = *s != NULL;
    if (!taken) { *s = e; ep->ncids++; }
    unlock(ep);
    if (taken) { free(e); return -1; }
    e->cnext = c->cids; c->cids = e;
    return 0;
}
static int cid_add(mq_conn_t *c, const ngtcp2_cid *cid) { return key_add(c, cid->data, cid->datalen); }
static void cid_remove(mq_conn_t *c, const uint8_t *p, size_t n) {
    for (cid_entry **k = &c->cids; *k; k = &(*k)->cnext) {
        cid_entry *e = *k;
        if (e->len != n || memcmp(e->data, p, n) != 0) continue;
        *k = e->cnext;
        lock(c->ep);
        *cid_slot(c->ep, e->data, e->len) = e->hnext;
        c->ep->ncids--;
        unlock(c->ep);
        free(e);
        return;
    }
}

/* The first byte of an ID we issue is its shard, under a mask made of the
 * others: to those without the key it is as random as they are. */
static uint8_t id_mask(const mq_endpoint_t *ep, const uint8_t *id) {
    return (uint8_t)cid_hash(ep->cfg.id_key, id + 1, CID_LEN - 1);
}
/* A random ID that leads here.  -1: no randomness. */
static int id_new(const mq_endpoint_t *ep, uint8_t *id) {
    if (RAND_bytes(id, CID_LEN) != 1) return -1;
    if (ep->cfg.shards > 1) id[0] = (uint8_t)(ep->cfg.shard ^ id_mask(ep, id));
    return 0;
}

/* A stateless reset carries a random ID, so it is found by the token at its
 * end.  Those the peer gave us are in the same table, under this key. */
static void token_key(uint8_t key[TOKEN_KEY], const uint8_t *token) {
    memset(key, 0, TOKEN_KEY);
    memcpy(key, token, NGTCP2_STATELESS_RESET_TOKENLEN);
}

/* ── Deadlines: a binary heap ─────────────────────────────────────────── */

static void heap_put(mq_endpoint_t *ep, size_t i, mq_conn_t *c) { ep->heap[i] = c; c->hidx = i; }
static void heap_fix(mq_endpoint_t *ep, size_t i) {
    mq_conn_t *c = ep->heap[i];
    for (; i > 1 && ep->heap[i / 2]->deadline > c->deadline; i /= 2) heap_put(ep, i, ep->heap[i / 2]);
    for (;;) {
        size_t k = i * 2;
        if (k > ep->nheap) break;
        if (k < ep->nheap && ep->heap[k + 1]->deadline < ep->heap[k]->deadline) k++;
        if (ep->heap[k]->deadline >= c->deadline) break;
        heap_put(ep, i, ep->heap[k]);
        i = k;
    }
    heap_put(ep, i, c);
}
static int heap_add(mq_endpoint_t *ep, mq_conn_t *c) {
    int rc = 0;
    lock(ep);
    if (ep->nheap + 1 >= ep->heap_cap) {
        size_t cap = ep->heap_cap ? ep->heap_cap * 2 : 64;
        mq_conn_t **h = realloc(ep->heap, cap * sizeof *h);
        if (h) { ep->heap = h; ep->heap_cap = cap; } else rc = -1;
    }
    if (rc == 0) { c->deadline = MQ_NEVER; heap_put(ep, ++ep->nheap, c); }
    unlock(ep);
    return rc;
}
static void heap_remove(mq_endpoint_t *ep, mq_conn_t *c) {
    lock(ep);
    if (c->hidx) {
        size_t i = c->hidx;
        mq_conn_t *last = ep->heap[ep->nheap--];
        c->hidx = 0;
        if (last != c) { heap_put(ep, i, last); heap_fix(ep, i); }
    }
    unlock(ep);
}

uint64_t mq_conn_deadline(mq_conn_t *c) {
    /* Over before the host had it: mq_tick sweeps it up. */
    if (c->why != MQ_OPEN) return c->host_done ? c->linger_until : c->accepted ? MQ_NEVER : c->now;
    return ngtcp2_conn_get_expiry2(c->q);
}
/* Tell the endpoint when [c] is next due.  One that is due already waits for
 * a moment more, so a host that ticks in a loop cannot spin on it. */
static void rekey(mq_conn_t *c, uint64_t now) {
    uint64_t d = mq_conn_deadline(c);
    if (d <= now) d = now + MQ_MS / 10;
    lock(c->ep);
    if (c->hidx && c->deadline != d) { c->deadline = d; heap_fix(c->ep, c->hidx); }
    unlock(c->ep);
}

/* ── Streams: bookkeeping ─────────────────────────────────────────────── */

static size_t sbucket(size_t n, int64_t id) { return (size_t)(((uint64_t)id * 0x9E3779B97F4A7C15u) >> 32) & (n - 1); }

static stream *stream_find(const mq_conn_t *c, int64_t id) {
    if (!c->nbuckets) return NULL;
    stream *s = c->table[sbucket(c->nbuckets, id)];
    while (s && s->id != id) s = s->hnext;
    return s;
}
static int is_local(const mq_conn_t *c, int64_t id) { return (int)(id & 1) == (int)c->server; }

static int stream_link(mq_conn_t *c, stream *s) {
    if (c->nstreams >= c->nbuckets) {
        size_t n = c->nbuckets ? c->nbuckets * 2 : 16;
        stream **t = calloc(n, sizeof *t);
        if (!t) return -1;
        for (size_t i = 0; i < c->nbuckets; i++)
            for (stream *x = c->table[i], *nx; x; x = nx) {
                nx = x->hnext;
                size_t b = sbucket(n, x->id);
                x->hnext = t[b]; t[b] = x;
            }
        free(c->table);
        c->table = t; c->nbuckets = n;
    }
    size_t b = sbucket(c->nbuckets, s->id);
    s->hnext = c->table[b]; c->table[b] = s;
    c->nstreams++;
    return 0;
}
static void set_sides(mq_conn_t *c, stream *s) {
    if (s->id & 2) { if (is_local(c, s->id)) s->rx_done = 1; else s->tx_done = 1; }
}

static void mark(mq_conn_t *c, stream *s) {
    if (s->dirty) return;
    s->dirty = 1; s->dnext = NULL; s->dprev = c->dirty_tail;
    if (c->dirty_tail) c->dirty_tail->dnext = s; else c->dirty_head = s;
    c->dirty_tail = s;
}
static void unmark(mq_conn_t *c, stream *s) {
    if (!s->dirty) return;
    s->dirty = 0;
    if (s->dprev) s->dprev->dnext = s->dnext; else c->dirty_head = s->dnext;
    if (s->dnext) s->dnext->dprev = s->dprev; else c->dirty_tail = s->dprev;
}
/* An event no longer holds. */
static void unmark_idle(mq_conn_t *c, stream *s) {
    if (!s->ev_opened && !s->ev_stopped && !s->ev_readable && !s->ev_writable) unmark(c, s);
}
static void send_off(mq_conn_t *c, stream *s) {
    if (!s->sending) return;
    s->sending = 0;
    if (s->sprev) s->sprev->snext = s->snext; else c->send_head = s->snext;
    if (s->snext) s->snext->sprev = s->sprev; else c->send_tail = s->sprev;
}
/* Queue [s] for sending if it has something to send and may. */
static void send_on(mq_conn_t *c, stream *s) {
    if (s->sending || s->blocked || s->stopped || s->gone) return;
    if (s->sent == s->queued && (!s->fin_wanted || s->fin_sent)) return;
    s->sending = 1; s->snext = NULL; s->sprev = c->send_tail;
    if (c->send_tail) c->send_tail->snext = s; else c->send_head = s;
    c->send_tail = s;
}
static void stream_drop(mq_conn_t *c, stream *s) {
    unmark(c, s); send_off(c, s);
    out_clear(c, s);
    bytes_clear(c->ep, &s->in);
    free(s);
}
/* Forget [s] once ngtcp2 has closed it and the host has ended both sides.  Only
 * then may the peer open another: that bounds what a slow host holds. */
static void stream_settle(mq_conn_t *c, stream *s) {
    if (s->kept ? !s->rx_done : !s->gone || !s->tx_done || !s->rx_done) return;
    int64_t id = s->id;
    int kept = s->kept;
    stream **k = &c->table[sbucket(c->nbuckets, id)];
    while (*k != s) k = &(*k)->hnext;
    *k = s->hnext;
    c->nstreams--;
    stream_drop(c, s);
    if (kept) return;
    if (is_local(c, id)) return;
    if (id & 2) ngtcp2_conn_extend_max_streams_uni(c->q, 1);
    else ngtcp2_conn_extend_max_streams_bidi(c->q, 1);
}
static void streams_clear(mq_conn_t *c) {
    for (size_t i = 0; i < c->nbuckets; i++)
        for (stream *s = c->table[i], *nx; s; s = nx) { nx = s->hnext; stream_drop(c, s); }
    free(c->table);
    c->table = NULL; c->nbuckets = c->nstreams = 0;
}
/* The connection is over, and ngtcp2 sends no stream data from here on.  A
 * stream the peer had finished stays until the host has read it: a peer that
 * finishes and leaves must not cost a slow reader the end. */
static void streams_end(mq_conn_t *c, int keep) {
    for (size_t i = 0; i < c->nbuckets; i++)
        for (stream **k = &c->table[i]; *k;) {
            stream *s = *k;
            if (keep && s->rx_fin && !s->rx_done && !s->rx_reset) {
                s->ev_writable = s->ev_stopped = 0;
                unmark_idle(c, s); send_off(c, s);
                out_clear(c, s);
                s->next_chunk = NULL;
                s->kept = 1;
                k = &s->hnext;
                continue;
            }
            *k = s->hnext;
            c->nstreams--;
            stream_drop(c, s);
        }
}
/* Throw away what was received and not read; the connection's window must not
 * shrink for it. */
static void discard_unread(mq_conn_t *c, stream *s) {
    if (s->unread) ngtcp2_conn_extend_max_offset(c->q, s->unread);
    s->unread = 0;
    bytes_clear(c->ep, &s->in);
}

/* ── ngtcp2 callbacks ─────────────────────────────────────────────────── */

#define FAILED NGTCP2_ERR_CALLBACK_FAILURE

static ngtcp2_conn *ref_get_conn(ngtcp2_crypto_conn_ref *r) { return ((mq_conn_t *)r->user_data)->q; }

static void on_rand(uint8_t *dest, size_t n, const ngtcp2_rand_ctx *ctx) {
    (void)ctx;
    if (RAND_bytes(dest, (int)n) != 1) abort(); /* no safe way on without randomness */
}
static int on_new_cid(ngtcp2_conn *q, ngtcp2_cid *cid, uint8_t *token, size_t len, void *ud) {
    (void)q;
    mq_conn_t *c = ud;
    if (len != CID_LEN || id_new(c->ep, cid->data) != 0) return FAILED;
    cid->datalen = len;
    if (ngtcp2_crypto_generate_stateless_reset_token(token, c->ep->cfg.secret, sizeof c->ep->cfg.secret, cid) != 0)
        return FAILED;
    if (cid_add(c, cid) != 0) return FAILED;
    lock(c->ep); c->ep->ids_issued++; unlock(c->ep);
    return 0;
}
static int on_remove_cid(ngtcp2_conn *q, const ngtcp2_cid *cid, void *ud) {
    (void)q;
    cid_remove(ud, cid->data, cid->datalen);
    return 0;
}
/* The peer's ID [cid], and its reset token, came into use or went out of it. */
static int on_peer_cid(ngtcp2_conn *q, ngtcp2_connection_id_status_type type, uint64_t seq, const ngtcp2_cid *cid,
                       const ngtcp2_stateless_reset_token *token, void *ud) {
    (void)q; (void)seq; (void)cid;
    if (!token) return 0;
    uint8_t key[TOKEN_KEY];
    token_key(key, token->data);
    if (type == NGTCP2_CONNECTION_ID_STATUS_TYPE_DEACTIVATE) cid_remove(ud, key, TOKEN_KEY);
    else key_add(ud, key, TOKEN_KEY); /* failing costs only the quick end a reset gives */
    return 0;
}
static int on_handshake(ngtcp2_conn *q, void *ud) {
    (void)q;
    mq_conn_t *c = ud;
    const unsigned char *alpn; unsigned n;
    SSL_get0_alpn_selected(c->ssl, &alpn, &n);
    if (n == 0) { c->no_alpn = 1; return FAILED; } /* RFC 9001, 8.1 */
    c->hs_done = c->ev_connected = 1;
    return 0;
}
static int on_reset_packet(ngtcp2_conn *q, const ngtcp2_pkt_stateless_reset *sr, void *ud) {
    (void)q; (void)sr;
    ((mq_conn_t *)ud)->got_reset = 1;
    return 0;
}
static int on_path(ngtcp2_conn *q, uint32_t flags, const ngtcp2_path *path, const ngtcp2_path *fallback, void *ud) {
    (void)q; (void)flags; (void)path; (void)fallback;
    mq_conn_t *c = ud;
    return allow(&c->paths, c->ep->cfg.max_paths, c->ep->cfg.flood_window, c->now) ? 0 : FAILED;
}
static int on_stream_open(ngtcp2_conn *q, int64_t id, void *ud) {
    mq_conn_t *c = ud;
    stream *s = calloc(1, sizeof *s);
    if (!s) return FAILED;
    s->id = id;
    set_sides(c, s);
    if (stream_link(c, s) != 0) { free(s); return FAILED; }
    ngtcp2_conn_set_stream_user_data(q, id, s);
    s->ev_opened = 1;
    mark(c, s);
    return 0;
}
static int on_stream_data(ngtcp2_conn *q, uint32_t flags, int64_t id, uint64_t off, const uint8_t *p,
                          size_t n, void *ud, void *sud) {
    (void)q; (void)off;
    mq_conn_t *c = ud;
    stream *s = sud ? sud : stream_find(c, id);
    if (!s || s->rx_done) { ngtcp2_conn_extend_max_offset(c->q, n); return 0; }
    size_t added;
    if (bytes_add(c->ep, &s->in, p, n, &added) != 0) return FAILED;
    s->unread += n;
    if (flags & NGTCP2_STREAM_DATA_FLAG_FIN) s->rx_fin = 1;
    s->ev_readable = 1;
    mark(c, s);
    return 0;
}
/* What [s] may hold unacknowledged. */
static size_t send_limit(const mq_conn_t *c, const stream *s) {
    size_t base = c->ep->cfg.max_send_buffer, most = c->ep->cfg.max_send_growth;
    if (most <= base) return base;
    ngtcp2_conn_info i;
    ngtcp2_conn_get_conn_info2(c->q, &i);
    size_t others = c->out_held - s->out.held;
    size_t share = 2 * i.cwnd > others ? (size_t)(2 * i.cwnd) - others : 0;
    if (share > most) share = most;
    return share > base ? share : base;
}

static int on_acked(ngtcp2_conn *q, int64_t id, uint64_t off, uint64_t n, void *ud, void *sud) {
    (void)q;
    mq_conn_t *c = ud;
    stream *s = sud ? sud : stream_find(c, id);
    if (!s || s->gone) return 0;
    uint64_t left = off + n - s->acked;
    s->acked = off + n;
    while (left > 0) {
        chunk *h = s->out.head;
        size_t k = h->len - h->start;
        if (left < k) { h->start += (size_t)left; break; }
        left -= k;
        /* The tail may still take more bytes; keep it unless it is full or idle. */
        if (s->next_chunk == h) s->next_chunk = NULL;
        c->out_held -= h->cap;
        bytes_pop(c->ep, &s->out);
    }
    if (s->want_writable && s->queued - s->acked <= send_limit(c, s) / 4 * 3) {
        s->want_writable = 0; s->ev_writable = 1;
        mark(c, s);
    }
    return 0;
}
static int on_stream_close(ngtcp2_conn *q, uint32_t flags, int64_t id, uint64_t code, void *ud, void *sud) {
    (void)flags; (void)code;
    mq_conn_t *c = ud;
    stream *s = sud ? sud : stream_find(c, id);
    if (!s) {
        if (!is_local(c, id)) {
            if (id & 2) ngtcp2_conn_extend_max_streams_uni(q, 1);
            else ngtcp2_conn_extend_max_streams_bidi(q, 1);
        }
        return 0;
    }
    s->gone = 1;
    send_off(c, s);
    s->next_chunk = NULL;
    out_clear(c, s); /* ngtcp2 no longer refers to it */
    stream_settle(c, s);
    return 0;
}
static int on_stream_reset(ngtcp2_conn *q, int64_t id, uint64_t final, uint64_t code, void *ud, void *sud) {
    (void)q; (void)final;
    mq_conn_t *c = ud;
    stream *s = sud ? sud : stream_find(c, id);
    if (!allow(&c->resets, c->ep->cfg.max_resets, c->ep->cfg.flood_window, c->now)) return FAILED;
    if (!s || s->rx_done) return 0;
    discard_unread(c, s);
    s->rx_reset = 1; s->rx_code = code;
    s->ev_readable = 1;
    mark(c, s);
    return 0;
}
static int on_stop_sending(ngtcp2_conn *q, int64_t id, uint64_t code, void *ud, void *sud) {
    (void)q;
    mq_conn_t *c = ud;
    stream *s = sud ? sud : stream_find(c, id);
    if (!allow(&c->resets, c->ep->cfg.max_resets, c->ep->cfg.flood_window, c->now)) return FAILED;
    if (!s || s->stopped) return 0;
    s->stopped = 1; s->tx_code = code;
    s->want_writable = s->ev_writable = 0;
    send_off(c, s);
    if (!s->tx_done) { s->ev_stopped = 1; mark(c, s); }
    unmark_idle(c, s);
    return 0;
}
static int on_stream_credit(ngtcp2_conn *q, int64_t id, uint64_t max, void *ud, void *sud) {
    (void)q; (void)max;
    stream *s = sud ? sud : stream_find(ud, id);
    if (s) { s->blocked = 0; send_on(ud, s); }
    return 0;
}
static int on_conn_credit(ngtcp2_conn *q, uint64_t max, void *ud) {
    (void)q; (void)max;
    mq_conn_t *c = ud;
    for (size_t i = 0; i < c->nbuckets; i++)
        for (stream *s = c->table[i]; s; s = s->hnext)
            if (s->blocked) { s->blocked = 0; send_on(c, s); }
    return 0;
}
static int on_more_streams(ngtcp2_conn *q, uint64_t max, void *ud) {
    (void)q; (void)max;
    mq_conn_t *c = ud;
    if (c->want_streams) { c->want_streams = 0; c->ev_streams = 1; }
    return 0;
}

static const ngtcp2_callbacks *callbacks(int server) {
    static const ngtcp2_callbacks both[2] = {
#define COMMON \
        .recv_crypto_data = ngtcp2_crypto_recv_crypto_data_cb, .encrypt = ngtcp2_crypto_encrypt_cb, \
        .decrypt = ngtcp2_crypto_decrypt_cb, .hp_mask = ngtcp2_crypto_hp_mask_cb, \
        .delete_crypto_aead_ctx = ngtcp2_crypto_delete_crypto_aead_ctx_cb, \
        .delete_crypto_cipher_ctx = ngtcp2_crypto_delete_crypto_cipher_ctx_cb, \
        .get_path_challenge_data = ngtcp2_crypto_get_path_challenge_data_cb, \
        .version_negotiation = ngtcp2_crypto_version_negotiation_cb, .update_key = ngtcp2_crypto_update_key_cb, \
        .rand = on_rand, .get_new_connection_id = on_new_cid, .remove_connection_id = on_remove_cid, \
        .dcid_status2 = on_peer_cid, \
        .handshake_completed = on_handshake, .recv_stateless_reset = on_reset_packet, \
        .begin_path_validation = on_path, .stream_open = on_stream_open, .recv_stream_data = on_stream_data, \
        .acked_stream_data_offset = on_acked, .stream_close = on_stream_close, .stream_reset = on_stream_reset, \
        .recv_stop_sending = on_stop_sending, .extend_max_stream_data = on_stream_credit, \
        .extend_max_data = on_conn_credit, .extend_max_local_streams_bidi = on_more_streams, \
        .extend_max_local_streams_uni = on_more_streams
        { COMMON, .client_initial = ngtcp2_crypto_client_initial_cb, .recv_retry = ngtcp2_crypto_recv_retry_cb },
        { COMMON, .recv_client_initial = ngtcp2_crypto_recv_client_initial_cb },
#undef COMMON
    };
    return &both[server];
}

/* ── Paths ────────────────────────────────────────────────────────────── */

static ngtcp2_path to_ng(const mq_path_t *p) {
    ngtcp2_path r;
    memset(&r, 0, sizeof r);
    r.local.addr = (ngtcp2_sockaddr *)&p->local;   r.local.addrlen = p->local_len;
    r.remote.addr = (ngtcp2_sockaddr *)&p->remote; r.remote.addrlen = p->remote_len;
    return r;
}
static void from_ng(mq_path_t *out, const ngtcp2_path *p) {
    memset(out, 0, sizeof *out);
    memcpy(&out->local, p->local.addr, p->local.addrlen);    out->local_len = p->local.addrlen;
    memcpy(&out->remote, p->remote.addr, p->remote.addrlen); out->remote_len = p->remote.addrlen;
}
static int same_remote(const mq_path_t *a, const mq_path_t *b) {
    if (a->remote.ss_family != b->remote.ss_family) return 0;
    if (a->remote.ss_family == AF_INET) {
        const struct sockaddr_in *x = (const void *)&a->remote, *y = (const void *)&b->remote;
        return x->sin_port == y->sin_port && x->sin_addr.s_addr == y->sin_addr.s_addr;
    }
    const struct sockaddr_in6 *x = (const void *)&a->remote, *y = (const void *)&b->remote;
    return x->sin6_port == y->sin6_port && memcmp(&x->sin6_addr, &y->sin6_addr, sizeof x->sin6_addr) == 0;
}

/* ── A connection's life ──────────────────────────────────────────────── */

/* The order matters: design, D1, rules 4 and 6. */
static void conn_teardown(mq_conn_t *c) {
    streams_clear(c);
    if (c->ssl) {
        SSL_set_app_data(c->ssl, NULL);
        SSL_set_shutdown(c->ssl, SSL_SENT_SHUTDOWN | SSL_RECEIVED_SHUTDOWN);
    }
    if (c->q) ngtcp2_conn_del(c->q);
    if (c->octx) ngtcp2_crypto_ossl_ctx_del(c->octx);
    if (c->ssl) SSL_free(c->ssl);
    c->q = NULL; c->octx = NULL; c->ssl = NULL;
}
static void half_open_done(mq_conn_t *c) { if (c->half_open) { c->half_open = 0; c->ep->half_open--; } }

static void accept_unlist(mq_conn_t *c) {
    if (!c->listed) return;
    mq_endpoint_t *ep = c->ep;
    mq_conn_t **k = &ep->accept_head, *before = NULL;
    while (*k != c) { before = *k; k = &(*k)->anext; }
    *k = c->anext;
    if (ep->accept_tail == c) ep->accept_tail = before;
    c->listed = 0;
}
static void cap_unblock(mq_conn_t *c) {
    if (!c->cap_blocked) return;
    c->cap_blocked = 0;
    lock(c->ep); c->ep->ncap--; unlock(c->ep);
}
static void conn_destroy(mq_conn_t *c) {
    mq_endpoint_t *ep = c->ep;
    heap_remove(ep, c);
    accept_unlist(c);
    half_open_done(c);
    cap_unblock(c);
    conn_teardown(c);
    while (c->cids) cid_remove(c, c->cids->data, c->cids->len);
    if (c->prev) c->prev->next = c->next; else ep->conns = c->next;
    if (c->next) c->next->prev = c->prev;
    ep->nconns--;
    free(c->close_pkt);
    free(c);
}

static int out_push(mq_endpoint_t *ep, const mq_path_t *path, const uint8_t *p, size_t n) {
    out_dgram *d;
    if (ep->nout >= OUT_MAX || !(d = malloc(sizeof *d + n))) return -1;
    d->next = NULL; d->path = *path; d->n = n;
    memcpy(d->data, p, n);
    if (ep->out_tail) ep->out_tail->next = d; else ep->out_head = d;
    ep->out_tail = d;
    ep->nout++;
    return 0;
}

/* The connection is over.  [ce] NULL: say nothing to the peer. */
static void conn_end(mq_conn_t *c, mq_close_kind why, uint64_t code, const uint8_t *reason, size_t n,
                     const ngtcp2_ccerr *ce, uint64_t now) {
    c->why = why; c->code = code;
    if (n > sizeof c->reason - 1) n = sizeof c->reason - 1;
    if (n) memcpy(c->reason, reason, n);
    c->reason[n] = 0;
    from_ng(&c->path, ngtcp2_conn_get_path2(c->q));
    if (ce) {
        uint8_t buf[MQ_MAX_DATAGRAM];
        ngtcp2_path_storage ps;
        ngtcp2_pkt_info pi;
        ngtcp2_path_storage_zero(&ps);
        ngtcp2_ssize k = ngtcp2_conn_write_connection_close(c->q, &ps.path, &pi, buf, sizeof buf, ce, now);
        if (k > 0 && (c->close_pkt = malloc((size_t)k))) {
            memcpy(c->close_pkt, buf, (size_t)k);
            c->close_len = (size_t)k;
            c->send_close = 1;
            if (ps.path.remote.addrlen) from_ng(&c->path, &ps.path);
        }
    }
    c->linger_until = ce || why == MQ_CLOSED_PEER || why == MQ_CLOSED_TRANSPORT
                          ? now + 3 * ngtcp2_conn_get_pto2(c->q) : 0;
    streams_end(c, why != MQ_CLOSED_LOCAL);
    cap_unblock(c);
    c->ev_streams = 0; c->ev_closed = 1;
    ERR_clear_error();
}

static void say_close(mq_conn_t *c) {
    if (c->send_close) out_push(c->ep, &c->path, c->close_pkt, c->close_len);
    c->send_close = 0;
}
/* The host has let go: keep only what late packets need. */
static void conn_linger(mq_conn_t *c, uint64_t now) {
    say_close(c);
    if (c->linger_until <= now) { conn_destroy(c); return; }
    accept_unlist(c);
    half_open_done(c);
    conn_teardown(c);
    c->host_done = 1;
    rekey(c, now);
}

/* ngtcp2 returned [rv]. */
static void conn_fail(mq_conn_t *c, int rv, uint64_t now) {
    ngtcp2_ccerr ce;
    ngtcp2_ccerr_default(&ce);
    if (c->no_alpn) {
        ngtcp2_ccerr_set_tls_alert(&ce, NO_APPLICATION_PROTOCOL, NULL, 0);
    } else if (rv == NGTCP2_ERR_IDLE_CLOSE) {
        conn_end(c, MQ_CLOSED_IDLE, 0, NULL, 0, NULL, now); return;
    } else if (rv == NGTCP2_ERR_HANDSHAKE_TIMEOUT) {
        conn_end(c, MQ_CLOSED_HANDSHAKE, 0, NULL, 0, NULL, now); return;
    } else if (rv == NGTCP2_ERR_DRAINING) {
        if (c->got_reset) { conn_end(c, MQ_CLOSED_RESET, 0, NULL, 0, NULL, now); return; }
        const ngtcp2_ccerr *p = ngtcp2_conn_get_ccerr2(c->q);
        conn_end(c, p->type == NGTCP2_CCERR_TYPE_APPLICATION ? MQ_CLOSED_PEER : MQ_CLOSED_TRANSPORT,
                 p->error_code, p->reason, p->reasonlen, NULL, now);
        return;
    } else if (rv == NGTCP2_ERR_CRYPTO) {
        ngtcp2_ccerr_set_tls_alert(&ce, ngtcp2_conn_get_tls_alert2(c->q), NULL, 0);
    } else {
        ngtcp2_ccerr_set_liberr(&ce, rv, NULL, 0);
    }
    const char *why = c->no_alpn ? "no application protocol" : ngtcp2_strerror(rv);
    conn_end(c, MQ_CLOSED_TRANSPORT, ce.error_code, (const uint8_t *)why, strlen(why), &ce, now);
}

static mq_conn_t *conn_alloc(mq_endpoint_t *ep, int server, uint64_t now) {
    mq_conn_t *c = calloc(1, sizeof *c);
    if (!c) return NULL;
    c->ep = ep; c->server = server ? 1 : 0; c->now = now;
    c->resets.since = c->paths.since = now;
    c->next = ep->conns;
    if (ep->conns) ep->conns->prev = c;
    ep->conns = c;
    ep->nconns++;
    if (heap_add(ep, c) != 0) { conn_destroy(c); return NULL; }
    return c;
}
static void conn_settings(const mq_endpoint_t *ep, ngtcp2_settings *st, ngtcp2_transport_params *p, uint64_t now) {
    const mq_config_t *g = &ep->cfg;
    ngtcp2_settings_default(st);
    st->initial_ts = now;
    st->handshake_timeout = g->handshake_timeout;
    st->max_tx_udp_payload_size = MQ_MAX_DATAGRAM;
    ngtcp2_transport_params_default(p);
    p->initial_max_data = g->conn_window;
    p->initial_max_stream_data_bidi_local = p->initial_max_stream_data_bidi_remote =
        p->initial_max_stream_data_uni = g->stream_window;
    p->initial_max_streams_bidi = g->max_streams_bidi;
    p->initial_max_streams_uni = g->max_streams_uni;
    p->max_idle_timeout = g->idle_timeout;
    /* The peer's IDs we hold.  Each move of a client takes a new one, and with
     * the default, 2, a second move before the first is settled finds none: its
     * packets are then dropped, those that bring new IDs among them, for good.
     * 8 is all ngtcp2 has room for. */
    p->active_connection_id_limit = 8;
}
static int random_cid(const mq_endpoint_t *ep, ngtcp2_cid *cid) {
    cid->datalen = CID_LEN;
    return id_new(ep, cid->data);
}
/* [c] has its ngtcp2_conn and its SSL. */
static int conn_tls(mq_conn_t *c) {
    if (ngtcp2_crypto_ossl_ctx_new(&c->octx, c->ssl) != 0) return -1;
    c->ref.get_conn = ref_get_conn;
    c->ref.user_data = c;
    SSL_set_app_data(c->ssl, &c->ref);
    if (c->server) {
        if (ngtcp2_crypto_ossl_configure_server_session(c->ssl) != 0) return -1;
        SSL_set_accept_state(c->ssl);
    } else {
        if (ngtcp2_crypto_ossl_configure_client_session(c->ssl) != 0) return -1;
        SSL_set_connect_state(c->ssl);
    }
    ngtcp2_conn_set_tls_native_handle(c->q, c->octx);
    return 0;
}

mq_conn_t *mq_connect(mq_endpoint_t *ep, SSL *ssl, const mq_path_t *path, uint64_t now) {
    mq_conn_t *c = ep->nconns < ep->cfg.max_conns ? conn_alloc(ep, 0, now) : NULL;
    if (!c) { SSL_free(ssl); return NULL; }
    c->ssl = ssl;
    c->accepted = 1;
    ngtcp2_settings st;
    ngtcp2_transport_params p;
    ngtcp2_cid dcid, scid;
    ngtcp2_path ng = to_ng(path);
    conn_settings(ep, &st, &p, now);
    if (random_cid(ep, &dcid) != 0 || random_cid(ep, &scid) != 0 || cid_add(c, &scid) != 0 ||
        ngtcp2_conn_client_new(&c->q, &dcid, &scid, &ng, NGTCP2_PROTO_VER_V1, callbacks(0), &st, &p, NULL, c) != 0 ||
        conn_tls(c) != 0) {
        conn_destroy(c);
        ERR_clear_error();
        return NULL;
    }
    rekey(c, now);
    return c;
}

/* ── Receiving ────────────────────────────────────────────────────────── */

static int conn_read(mq_conn_t *c, const mq_path_t *path, uint8_t ecn, const uint8_t *p, size_t n, uint64_t now) {
    ngtcp2_path ng = to_ng(path);
    ngtcp2_pkt_info pi = {.ecn = ecn};
    return ngtcp2_conn_read_pkt(c->q, &ng, &pi, p, n, at(c, now));
}

static void strike(mq_endpoint_t *ep, uint64_t now) { allow(&ep->strikes, 0, STRIKE_WINDOW, now); }
static uint32_t strikes(const mq_endpoint_t *ep, uint64_t now) {
    return now - ep->strikes.since < STRIKE_WINDOW ? ep->strikes.used : 0;
}

/* After ngtcp2 has worked on [c]: end it if it failed, offer it if it is new.
 * NULL: the host has nothing to do with it. */
static mq_conn_t *conn_after(mq_conn_t *c, int rv) {
    mq_endpoint_t *ep = c->ep;
    uint64_t now = c->now;
    if (rv != 0) {
        if (!c->accepted && c->hs_done) {
            /* A client that is who it says, faster than the host accepts:
             * what it sent before it heard of the close must find it. */
            conn_fail(c, rv, now);
            conn_linger(c, now);
            return NULL;
        }
        if (!c->accepted) {
            /* Gone at once.  Anyone can forge what brings us here, from any
             * address: it must not hold a place, and it counts towards Retry. */
            if (rv != NGTCP2_ERR_RETRY) strike(ep, now);
            if (rv != NGTCP2_ERR_RETRY && rv != NGTCP2_ERR_DROP_CONN) { conn_fail(c, rv, now); say_close(c); }
            conn_destroy(c);
            return NULL;
        }
        conn_fail(c, rv, now);
    } else if (c->server && c->hs_done && !c->accepted && !c->listed) {
        half_open_done(c);
        c->listed = 1; c->anext = NULL;
        if (ep->accept_tail) ep->accept_tail->anext = c; else ep->accept_head = c;
        ep->accept_tail = c;
    }
    rekey(c, now);
    return c;
}

static void early_expire(mq_endpoint_t *ep, uint64_t now) {
    for (early **k = &ep->early; *k;) {
        early *e = *k;
        if (e->until > now) { k = &e->next; continue; }
        *k = e->next;
        ep->nearly--;
        free(e);
    }
}
/* 0: no room. */
static int early_hold(mq_endpoint_t *ep, const ngtcp2_cid *dcid, const mq_path_t *path, const uint8_t *p, size_t n, uint64_t now) {
    early *e;
    if (ep->nearly >= ep->cfg.max_early || !(e = malloc(sizeof *e + n))) { ep->dropped++; return 0; }
    e->dcid = *dcid; e->path = *path; e->until = now + ep->cfg.early_hold; e->n = n;
    memcpy(e->data, p, n);
    e->next = ep->early; ep->early = e;
    ep->nearly++;
    return 1;
}

static void send_version_negotiation(mq_endpoint_t *ep, const mq_path_t *path, const ngtcp2_version_cid *vc) {
    static const uint32_t ours[] = {NGTCP2_PROTO_VER_V1, NGTCP2_PROTO_VER_V2};
    uint8_t buf[MQ_MAX_DATAGRAM], r;
    if (RAND_bytes(&r, 1) != 1) return;
    ngtcp2_ssize k = ngtcp2_pkt_write_version_negotiation(buf, sizeof buf, r, vc->scid, vc->scidlen,
                                                          vc->dcid, vc->dcidlen, ours, 2);
    if (k > 0) out_push(ep, path, buf, (size_t)k);
}
static void send_stateless_reset(mq_endpoint_t *ep, const mq_path_t *path, const ngtcp2_version_cid *vc, size_t got) {
    uint8_t buf[RESET_MAX_LEN], rnd[RESET_MAX_LEN];
    /* Shorter than what it answers, so two endpoints cannot keep it going. */
    size_t len = got - 1 < RESET_MAX_LEN ? got - 1 : RESET_MAX_LEN;
    if (len < NGTCP2_STATELESS_RESET_TOKENLEN + NGTCP2_MIN_STATELESS_RESET_RANDLEN) return;
    ngtcp2_stateless_reset_token token;
    ngtcp2_cid cid;
    ngtcp2_cid_init(&cid, vc->dcid, vc->dcidlen);
    size_t nr = len - NGTCP2_STATELESS_RESET_TOKENLEN;
    if (ngtcp2_crypto_generate_stateless_reset_token(token.data, ep->cfg.secret, sizeof ep->cfg.secret, &cid) != 0 ||
        RAND_bytes(rnd, (int)nr) != 1) return;
    ngtcp2_ssize k = ngtcp2_pkt_write_stateless_reset2(buf, len, &token, rnd, nr);
    if (k > 0 && out_push(ep, path, buf, (size_t)k) == 0) ep->stateless_resets++;
}
static void send_retry(mq_endpoint_t *ep, const mq_path_t *path, const ngtcp2_pkt_hd *hd, uint64_t now) {
    uint8_t token[NGTCP2_CRYPTO_MAX_RETRY_TOKENLEN2], buf[MQ_MAX_DATAGRAM];
    ngtcp2_cid scid;
    ngtcp2_path ng = to_ng(path);
    if (random_cid(ep, &scid) != 0) return;
    ngtcp2_ssize t = ngtcp2_crypto_generate_retry_token2(token, ep->cfg.secret, sizeof ep->cfg.secret, hd->version,
                                                         ng.remote.addr, ng.remote.addrlen, &scid, &hd->dcid, now);
    if (t < 0) return;
    ngtcp2_ssize k = ngtcp2_crypto_write_retry(buf, sizeof buf, hd->version, &hd->scid, &scid, &hd->dcid, token, (size_t)t);
    if (k > 0 && out_push(ep, path, buf, (size_t)k) == 0) ep->retries++;
}

/* A first packet from a client.  Everything here is before its address or its
 * keys are proven, so the cheap refusals come first. */
static mq_conn_t *feed_new(mq_endpoint_t *ep, const mq_path_t *path, uint8_t ecn, const uint8_t *p, size_t n, uint64_t now) {
    ngtcp2_pkt_hd hd;
    ngtcp2_cid odcid;
    int validated = 0;
    if (!ep->cfg.server_ctx || ngtcp2_accept(&hd, p, n) != 0) return NULL;
    early_expire(ep, now);
    lock(ep);
    int full = ep->buffered >= ep->cfg.max_buffered;
    unlock(ep);
    if (full || ep->nconns >= ep->cfg.max_conns || ep->half_open >= ep->cfg.max_half_open) {
        ep->dropped++;
        return NULL;
    }
    if (ep->refusing) {
        uint8_t buf[MQ_MAX_DATAGRAM];
        ngtcp2_ssize k = ngtcp2_crypto_write_connection_close(buf, sizeof buf, hd.version, &hd.scid, &hd.dcid,
                                                              NGTCP2_CONNECTION_REFUSED, NULL, 0);
        if (k > 0) out_push(ep, path, buf, (size_t)k);
        ep->dropped++;
        return NULL;
    }
    if (hd.tokenlen > 0 && hd.token[0] == NGTCP2_CRYPTO_TOKEN_MAGIC_RETRY2) {
        ngtcp2_path ng = to_ng(path);
        if (ngtcp2_crypto_verify_retry_token2(&odcid, hd.token, hd.tokenlen, ep->cfg.secret, sizeof ep->cfg.secret,
                                              hd.version, ng.remote.addr, ng.remote.addrlen, &hd.dcid,
                                              ep->cfg.retry_timeout, now) != 0) {
            uint8_t buf[MQ_MAX_DATAGRAM];
            ngtcp2_ssize k = ngtcp2_crypto_write_connection_close(buf, sizeof buf, hd.version, &hd.scid, &hd.dcid,
                                                                  NGTCP2_INVALID_TOKEN, NULL, 0);
            if (k > 0) out_push(ep, path, buf, (size_t)k);
            ep->dropped++;
            return NULL;
        }
        validated = 1;
    } else if (ep->half_open + ep->nearly + strikes(ep, now) >= ep->cfg.retry_half_open) {
        send_retry(ep, path, &hd, now);
        return NULL;
    }

    mq_conn_t *c = conn_alloc(ep, 1, now);
    if (!c) { ep->dropped++; return NULL; }
    c->half_open = 1; ep->half_open++;
    ngtcp2_settings st;
    ngtcp2_transport_params tp;
    ngtcp2_cid scid;
    ngtcp2_path ng = to_ng(path);
    conn_settings(ep, &st, &tp, now);
    tp.original_dcid = validated ? odcid : hd.dcid;
    tp.original_dcid_present = 1;
    if (validated) {
        tp.retry_scid = hd.dcid; tp.retry_scid_present = 1;
        st.token = hd.token; st.tokenlen = hd.tokenlen; st.token_type = NGTCP2_TOKEN_TYPE_RETRY;
    }
    tp.stateless_reset_token_present = 1;
    if (random_cid(ep, &scid) != 0 ||
        ngtcp2_crypto_generate_stateless_reset_token(tp.stateless_reset_token, ep->cfg.secret, sizeof ep->cfg.secret, &scid) != 0 ||
        cid_add(c, &scid) != 0 || cid_add(c, &hd.dcid) != 0 ||
        ngtcp2_conn_server_new(&c->q, &hd.scid, &scid, &ng, hd.version, callbacks(1), &st, &tp, NULL, c) != 0 ||
        !(c->ssl = SSL_new(ep->cfg.server_ctx)) || conn_tls(c) != 0) {
        conn_destroy(c);
        ERR_clear_error();
        ep->dropped++;
        return NULL;
    }
    int rv = conn_read(c, path, ecn, p, n, now);
    if (rv == NGTCP2_ERR_RETRY && !validated && !early_hold(ep, &hd.dcid, path, p, n, now)) { /* rule 5 */
        strike(ep, now);
        send_retry(ep, path, &hd, now); /* keeps nothing, and lets an honest client start again */
    }
    c = conn_after(c, rv);
    /* The other half may have come first. */
    for (early **k = &ep->early; c && *k;) {
        early *e = *k;
        if (!ngtcp2_cid_eq(&e->dcid, &hd.dcid) || !same_remote(&e->path, path)) { k = &e->next; continue; }
        *k = e->next;
        ep->nearly--;
        c = conn_after(c, conn_read(c, &e->path, 0, e->data, e->n, now));
        free(e);
    }
    return c;
}

mq_conn_t *mq_feed(mq_endpoint_t *ep, const mq_path_t *path, uint8_t ecn, const uint8_t *p, size_t n, uint64_t now) {
    ngtcp2_version_cid vc;
    if (n == 0) return NULL; /* rule 1 */
    int rv = ngtcp2_pkt_decode_version_cid(&vc, p, n, CID_LEN);
    if (rv == NGTCP2_ERR_VERSION_NEGOTIATION) {
        if (ep->cfg.server_ctx) send_version_negotiation(ep, path, &vc); /* ngtcp2 checked it is 1,200 bytes */
        return NULL;
    }
    if (rv != 0) return NULL;
    mq_conn_t *c = vc.dcidlen <= NGTCP2_MAX_CIDLEN ? cid_find(ep, vc.dcid, vc.dcidlen) : NULL;
    if (!c && !(p[0] & 0x80) && n >= NGTCP2_STATELESS_RESET_TOKENLEN + NGTCP2_MIN_STATELESS_RESET_RANDLEN) {
        uint8_t key[TOKEN_KEY];
        token_key(key, p + n - NGTCP2_STATELESS_RESET_TOKENLEN);
        c = cid_find(ep, key, TOKEN_KEY);
    }
    if (!c) {
        if (vc.version != 0) return feed_new(ep, path, ecn, p, n, now);
        /* Only here: a client may not change its address before it has these
         * short packets, and until then its packets all come to one shard. */
        if (ep->cfg.shards > 1 && !(p[0] & 0x80) && vc.dcidlen == CID_LEN) {
            unsigned owner = vc.dcid[0] ^ id_mask(ep, vc.dcid);
            if (owner < ep->cfg.shards && owner != ep->cfg.shard) {
                ep->elsewhere++;
                ep->cfg.elsewhere(ep->cfg.ud, owner, path, ecn, p, n);
                return NULL;
            }
        }
        if (ep->cfg.server_ctx && !(p[0] & 0x80)) send_stateless_reset(ep, path, &vc, n);
        return NULL;
    }
    conn_lock(c);
    mq_conn_t *r;
    if (c->why != MQ_OPEN) {
        /* Say the close again, ever more rarely (RFC 9000, 10.2.1). */
        uint32_t k = ++c->late;
        if (c->close_pkt && (k & (k - 1)) == 0) {
            if (c->host_done) out_push(ep, &c->path, c->close_pkt, c->close_len);
            else c->send_close = 1;
        }
        r = c->host_done ? NULL : c;
        conn_unlock(c);
        return r;
    }
    r = conn_after(c, conn_read(c, path, ecn, p, n, now));
    if (r) conn_unlock(c); /* else it is gone, and had no lock */
    return r;
}

size_t mq_endpoint_send(mq_endpoint_t *ep, mq_path_t *path, uint8_t *buf) {
    out_dgram *d = ep->out_head;
    if (!d) return 0;
    if (!(ep->out_head = d->next)) ep->out_tail = NULL;
    ep->nout--;
    size_t n = d->n;
    *path = d->path;
    memcpy(buf, d->data, n);
    free(d);
    return n;
}

/* ── Time ─────────────────────────────────────────────────────────────── */

uint64_t mq_endpoint_deadline(mq_endpoint_t *ep) {
    lock(ep);
    uint64_t t = ep->nheap ? ep->heap[1]->deadline : MQ_NEVER;
    if (ep->ncap && ep->cap_next < t) t = ep->cap_next;
    unlock(ep);
    for (early *e = ep->early; e; e = e->next) if (e->until < t) t = e->until;
    return t;
}

int mq_endpoint_blocked(mq_endpoint_t *ep) {
    lock(ep);
    int r = ep->ncap > 0;
    unlock(ep);
    return r;
}

/* Writers that found the endpoint full: is there room again? */
static mq_conn_t *cap_retry(mq_endpoint_t *ep, uint64_t now) {
    lock(ep);
    int due = ep->ncap && ep->cap_next <= now, room = ep->buffered < ep->cfg.max_buffered;
    unlock(ep);
    if (!due) return NULL;
    for (mq_conn_t *c = room ? ep->conns : NULL; c; c = c->next) {
        conn_lock(c);
        int was = c->cap_blocked;
        if (was) {
            cap_unblock(c);
            for (size_t i = 0; i < c->nbuckets; i++)
                for (stream *s = c->table[i]; s; s = s->hnext)
                    if (s->want_writable) { s->want_writable = 0; s->ev_writable = 1; mark(c, s); }
        }
        conn_unlock(c);
        if (was) return c;
    }
    lock(ep); ep->cap_next = now + CAP_POLL; unlock(ep);
    return NULL;
}

mq_conn_t *mq_tick(mq_endpoint_t *ep, uint64_t now) {
    early_expire(ep, now);
    for (;;) {
        lock(ep);
        mq_conn_t *c = ep->nheap && ep->heap[1]->deadline <= now ? ep->heap[1] : NULL;
        unlock(ep);
        if (!c) return cap_retry(ep, now);
        if (c->host_done || (!c->accepted && c->why != MQ_OPEN)) { conn_destroy(c); continue; }
        conn_lock(c);
        mq_conn_t *r = c;
        if (c->why == MQ_OPEN) r = conn_after(c, ngtcp2_conn_handle_expiry(c->q, at(c, now)));
        else rekey(c, now);
        if (!r) continue; /* gone, and had no lock */
        conn_unlock(c);
        return r;
    }
}

/* ── Endpoint ─────────────────────────────────────────────────────────── */

int mq_config_default(mq_config_t *g) {
    memset(g, 0, sizeof *g);
    g->max_conns = 10000; g->max_half_open = 1000; g->retry_half_open = 100;
    g->max_streams_bidi = g->max_streams_uni = 100;
    g->stream_window = 256u << 10; g->conn_window = 1u << 20;
    g->max_send_buffer = 256u << 10; g->max_buffered = 256u << 20;
    g->max_resets = 1000; g->max_paths = 32; g->flood_window = 30000 * MQ_MS;
    g->max_early = 64; g->early_hold = 100 * MQ_MS;
    g->handshake_timeout = 10000 * MQ_MS; g->idle_timeout = 30000 * MQ_MS; g->retry_timeout = 10000 * MQ_MS;
    return RAND_bytes(g->secret, sizeof g->secret) == 1 && RAND_bytes(g->id_key, sizeof g->id_key) == 1 ? 0 : -1;
}

int mq_client_hello(SSL *ssl, int *alert, void *arg) {
    (void)arg;
    const unsigned char *p;
    size_t n;
    if (SSL_client_hello_get0_ext(ssl, TLSEXT_TYPE_quic_transport_parameters, &p, &n)) return SSL_CLIENT_HELLO_SUCCESS;
    *alert = SSL_AD_MISSING_EXTENSION;
    return SSL_CLIENT_HELLO_ERROR;
}

mq_endpoint_t *mq_endpoint_new(const mq_config_t *cfg) {
    mq_endpoint_t *ep = calloc(1, sizeof *ep);
    if (!ep) return NULL;
    ep->cfg = *cfg;
    ep->cid_buckets = 64;
    ep->cids = calloc(ep->cid_buckets, sizeof *ep->cids);
    if (!ep->cids || RAND_bytes(ep->hash_key, sizeof ep->hash_key) != 1) { free(ep->cids); free(ep); return NULL; }
    if (cfg->server_ctx) SSL_CTX_up_ref(cfg->server_ctx);
    return ep;
}
void mq_endpoint_set_server_ctx(mq_endpoint_t *ep, SSL_CTX *ctx) {
    if (ctx) SSL_CTX_up_ref(ctx);
    SSL_CTX_free(ep->cfg.server_ctx);        /* connections hold their own */
    ep->cfg.server_ctx = ctx;
}
void mq_endpoint_free(mq_endpoint_t *ep) {
    if (!ep) return;
    while (ep->conns) conn_destroy(ep->conns);
    while (ep->out_head) { out_dgram *d = ep->out_head; ep->out_head = d->next; free(d); }
    early_expire(ep, UINT64_MAX);
    assert(ep->buffered == 0 && ep->ncids == 0);
    SSL_CTX_free(ep->cfg.server_ctx);
    free(ep->heap);
    free(ep->cids);
    OPENSSL_cleanse(ep->cfg.secret, sizeof ep->cfg.secret);
    OPENSSL_cleanse(ep->cfg.id_key, sizeof ep->cfg.id_key);
    free(ep);
}
void mq_endpoint_stats(mq_endpoint_t *ep, mq_endpoint_stats_t *o) {
    lock(ep);
    *o = (mq_endpoint_stats_t){ep->nconns, ep->half_open, ep->ncids, ep->nearly, ep->buffered, ep->ids_issued, ep->retries, ep->dropped, ep->stateless_resets, ep->elsewhere};
    unlock(ep);
}

void mq_endpoint_refuse(mq_endpoint_t *ep) { ep->refusing = 1; }

mq_conn_t *mq_accept(mq_endpoint_t *ep) {
    mq_conn_t *c = ep->accept_head;
    if (!c) return NULL;
    accept_unlist(c);
    c->accepted = 1;
    return c;
}

/* ── Connections, for the host ────────────────────────────────────────── */

int mq_conn_event(mq_conn_t *c, mq_event_t *ev) {
    *ev = (mq_event_t){MQ_EV_NONE, -1, 0, NULL};
    if (c->ev_connected) { c->ev_connected = 0; ev->kind = MQ_EV_CONNECTED; return 1; }
    stream *s = c->dirty_head;
    if (s) {
        ev->stream = s->id;
        ev->user = s->user;
        if (s->ev_opened) { s->ev_opened = 0; ev->kind = MQ_EV_OPENED; }
        else if (s->ev_stopped) { s->ev_stopped = 0; ev->kind = MQ_EV_STOPPED; ev->code = s->tx_code; }
        else if (s->ev_readable) { s->ev_readable = 0; ev->kind = MQ_EV_READABLE; }
        else { assert(s->ev_writable); s->ev_writable = 0; ev->kind = MQ_EV_WRITABLE; }
        unmark(c, s);
        if (s->ev_stopped || s->ev_readable || s->ev_writable) mark(c, s);
        return 1;
    }
    if (c->ev_streams) { c->ev_streams = 0; ev->kind = MQ_EV_STREAMS; return 1; }
    if (c->ev_closed) { c->ev_closed = 0; ev->kind = MQ_EV_CLOSED; ev->code = c->code; return 1; }
    return 0;
}

/* The unsent bytes of [s], as pieces for ngtcp2. */
static size_t unsent(const stream *s, ngtcp2_vec *v, size_t max, size_t *total) {
    size_t n = 0;
    *total = 0;
    const chunk *k = s->next_chunk ? s->next_chunk : s->out.head;
    size_t off = s->next_chunk ? s->next_off : k ? k->start : 0;
    if (s->sent == s->queued) return 0;
    for (; k && n < max; k = k->next, off = k ? k->start : 0) {
        if (k->len == off) continue;
        v[n].base = (uint8_t *)k->data + off;
        v[n].len = k->len - off;
        *total += v[n++].len;
    }
    return n;
}
static void sent_bytes(stream *s, size_t n) {
    chunk *k = s->next_chunk ? s->next_chunk : s->out.head;
    size_t off = s->next_chunk ? s->next_off : k ? k->start : 0;
    s->sent += n;
    while (n > 0) {
        size_t have = k->len - off;
        if (n < have) { off += n; break; }
        n -= have;
        if (!k->next) { off = k->len; break; }
        k = k->next; off = k->start;
    }
    s->next_chunk = k; s->next_off = off;
}

static size_t take_close(mq_conn_t *c, mq_path_t *path, uint8_t *ecn, uint8_t *buf) {
    if (!c->send_close) return 0;
    c->send_close = 0;
    *path = c->path; *ecn = 0;
    memcpy(buf, c->close_pkt, c->close_len);
    return c->close_len;
}

size_t mq_conn_send(mq_conn_t *c, mq_path_t *path, uint8_t *ecn, uint8_t *buf, uint64_t now) {
    if (c->why != MQ_OPEN) return take_close(c, path, ecn, buf);
    ngtcp2_path_storage ps;
    ngtcp2_pkt_info pi = {0};
    ngtcp2_path_storage_zero(&ps);
    now = at(c, now);
    for (;;) {
        stream *s = c->send_head;
        ngtcp2_vec v[16];
        size_t total = 0, nv = s ? unsent(s, v, 16, &total) : 0;
        /* No credit left for the connection: ngtcp2 would only write nothing,
         * and a stream behind this one may have an end to send, which is free. */
        if (total > 0 && ngtcp2_conn_get_max_data_left2(c->q) == 0) { send_off(c, s); s->blocked = 1; continue; }
        uint32_t flags = NGTCP2_WRITE_STREAM_FLAG_NONE;
        int fin = 0;
        if (s) {
            flags |= NGTCP2_WRITE_STREAM_FLAG_MORE;
            fin = s->fin_wanted && s->sent + total == s->queued;
            if (fin) flags |= NGTCP2_WRITE_STREAM_FLAG_FIN;
        }
        ngtcp2_ssize took = -1;
        ngtcp2_ssize n = ngtcp2_conn_writev_stream(c->q, &ps.path, &pi, buf, MQ_MAX_DATAGRAM, &took, flags,
                                                   s ? s->id : -1, nv ? v : NULL, nv, now);
        if (s && took >= 0) {
            sent_bytes(s, (size_t)took);
            if (fin && (size_t)took == total) s->fin_sent = 1;
            send_off(c, s); /* to the back: streams take turns */
            send_on(c, s);
        }
        if (n == NGTCP2_ERR_WRITE_MORE) continue;
        if (n == NGTCP2_ERR_STREAM_DATA_BLOCKED) { send_off(c, s); s->blocked = 1; continue; }
        if (n == NGTCP2_ERR_STREAM_SHUT_WR || n == NGTCP2_ERR_STREAM_NOT_FOUND) { send_off(c, s); continue; }
        if (n < 0) {
            conn_fail(c, (int)n, now);
            rekey(c, now);
            return take_close(c, path, ecn, buf);
        }
        if (n == 0) {
            ngtcp2_conn_update_pkt_tx_time(c->q, now);
            c->burst = 0;
            rekey(c, now);
            return 0;
        }
        c->burst += (size_t)n;
        if (c->burst >= ngtcp2_conn_get_send_quantum2(c->q)) {
            ngtcp2_conn_update_pkt_tx_time(c->q, now);
            c->burst = 0;
        }
        from_ng(path, &ps.path);
        *ecn = pi.ecn;
        return (size_t)n;
    }
}

mq_close_kind mq_conn_closed(const mq_conn_t *c, uint64_t *code, const char **reason) {
    if (code) *code = c->code;
    if (reason) *reason = c->reason;
    return c->why;
}
void mq_conn_close(mq_conn_t *c, uint64_t code, const char *reason, size_t n, uint64_t now) {
    if (c->why != MQ_OPEN) return;
    if (n > sizeof c->reason - 1) n = sizeof c->reason - 1;
    ngtcp2_ccerr ce;
    ngtcp2_ccerr_default(&ce);
    ngtcp2_ccerr_set_application_error(&ce, code, (const uint8_t *)reason, n);
    now = at(c, now);
    conn_end(c, MQ_CLOSED_LOCAL, code, (const uint8_t *)reason, n, &ce, now);
    rekey(c, now);
}
void mq_conn_free(mq_conn_t *c, uint64_t now) {
    mq_conn_close(c, 0, "", 0, now);
    c->user = NULL;
    conn_linger(c, at(c, now));
}

void  mq_conn_keep_alive(mq_conn_t *c, uint64_t every) { if (c->q) ngtcp2_conn_set_keep_alive_timeout(c->q, every); }
void  mq_conn_set_user(mq_conn_t *c, void *user) { c->user = user; }
void *mq_conn_user(const mq_conn_t *c) { return c->user; }
void  mq_conn_path(const mq_conn_t *c, mq_path_t *out) {
    if (c->why != MQ_OPEN) *out = c->path; else from_ng(out, ngtcp2_conn_get_path2(c->q));
}
SSL *mq_conn_ssl(const mq_conn_t *c) { return c->ssl; }
int  mq_conn_established(const mq_conn_t *c) { return c->hs_done && c->why == MQ_OPEN; }

size_t mq_conn_streams(const mq_conn_t *c) { return c->nstreams; }
void mq_conn_stats(const mq_conn_t *c, mq_conn_stats_t *o) {
    memset(o, 0, sizeof *o);
    if (!c->q) return;
    ngtcp2_conn_info i;
    ngtcp2_conn_get_conn_info2(c->q, &i);
    *o = (mq_conn_stats_t){i.smoothed_rtt, i.cwnd, i.bytes_sent, i.bytes_recv, i.pkt_sent, i.pkt_recv, i.pkt_lost};
}

/* ── Streams, for the host ────────────────────────────────────────────── */

mq_rc mq_stream_open(mq_conn_t *c, int uni, int64_t *id) {
    if (c->why != MQ_OPEN) return MQ_CLOSED;
    stream *s = calloc(1, sizeof *s);
    if (!s) return MQ_NOMEM;
    int rv = uni ? ngtcp2_conn_open_uni_stream(c->q, &s->id, s) : ngtcp2_conn_open_bidi_stream(c->q, &s->id, s);
    if (rv != 0) {
        free(s);
        if (rv != NGTCP2_ERR_STREAM_ID_BLOCKED) return MQ_NOMEM;
        c->want_streams = 1;
        return MQ_AGAIN;
    }
    set_sides(c, s);
    if (stream_link(c, s) != 0) {
        ngtcp2_conn_set_stream_user_data(c->q, s->id, NULL);
        ngtcp2_conn_shutdown_stream(c->q, 0, s->id, 0);
        free(s);
        return MQ_NOMEM;
    }
    *id = s->id;
    return MQ_OK;
}

int mq_stream_set_user(mq_conn_t *c, int64_t id, void *user) {
    stream *s = stream_find(c, id);
    if (s) s->user = user;
    return s != NULL;
}

mq_rc mq_stream_write(mq_conn_t *c, int64_t id, const uint8_t *p, size_t n, size_t *taken, uint64_t *code) {
    *taken = 0;
    stream *s = c->why == MQ_OPEN ? stream_find(c, id) : NULL;
    if (!s || s->tx_done) return MQ_CLOSED;
    if (s->stopped) {
        *code = s->tx_code;
        s->tx_done = 1;
        stream_settle(c, s);
        return MQ_STOPPED;
    }
    size_t held = (size_t)(s->queued - s->acked), max = send_limit(c, s);
    size_t room = held < max ? max - held : 0, k = n < room ? n : room;
    if (k > 0) {
        lock(c->ep);
        size_t left = c->ep->buffered < c->ep->cfg.max_buffered ? c->ep->cfg.max_buffered - c->ep->buffered : 0;
        if (k > left) {
            k = left;
            if (!c->cap_blocked) { c->cap_blocked = 1; c->ep->ncap++; }
        }
        unlock(c->ep);
    }
    size_t added, before = s->out.held;
    int rc = bytes_add(c->ep, &s->out, p, k, &added);
    c->out_held += s->out.held - before;
    s->queued += added;
    *taken = added;
    if (added < n) s->want_writable = 1;
    send_on(c, s);
    return rc != 0 && added == 0 ? MQ_NOMEM : MQ_OK;
}
mq_rc mq_stream_finish(mq_conn_t *c, int64_t id) {
    stream *s = c->why == MQ_OPEN ? stream_find(c, id) : NULL;
    if (!s || s->tx_done) return MQ_CLOSED;
    s->tx_done = s->fin_wanted = 1;
    s->want_writable = s->ev_writable = 0;
    unmark_idle(c, s);
    send_on(c, s);
    stream_settle(c, s);
    return MQ_OK;
}
mq_rc mq_stream_reset(mq_conn_t *c, int64_t id, uint64_t code) {
    stream *s = c->why == MQ_OPEN ? stream_find(c, id) : NULL;
    if (!s || (s->id & 2 && !is_local(c, id))) return MQ_CLOSED;
    s->tx_done = 1;
    s->want_writable = s->ev_writable = 0;
    unmark_idle(c, s);
    send_off(c, s);
    if (!s->gone) ngtcp2_conn_shutdown_stream_write(c->q, 0, id, code);
    s->queued = s->sent; s->fin_wanted = 0; /* nothing more to send */
    stream_settle(c, s);
    return MQ_OK;
}
mq_rc mq_stream_read(mq_conn_t *c, int64_t id, uint8_t *buf, size_t cap, size_t *got, uint64_t *code) {
    *got = 0;
    stream *s = stream_find(c, id);
    if (!s || s->rx_done) return MQ_CLOSED;
    if (s->rx_reset) {
        *code = s->rx_code;
        s->rx_done = 1;
        stream_settle(c, s);
        return MQ_RESET;
    }
    while (*got < cap && s->in.head) {
        chunk *h = s->in.head;
        size_t k = h->len - h->start < cap - *got ? h->len - h->start : cap - *got;
        memcpy(buf + *got, h->data + h->start, k);
        h->start += k; *got += k;
        if (h->start == h->len) bytes_pop(c->ep, &s->in);
    }
    if (*got > 0) {
        s->unread -= *got;
        if (s->kept) return MQ_OK;
        if (!s->gone) ngtcp2_conn_extend_max_stream_offset(c->q, id, *got);
        ngtcp2_conn_extend_max_offset(c->q, *got);
        return MQ_OK;
    }
    if (!s->rx_fin || s->unread) return MQ_AGAIN;
    s->rx_done = 1;
    stream_settle(c, s);
    return MQ_FIN;
}
mq_rc mq_stream_stop(mq_conn_t *c, int64_t id, uint64_t code) {
    stream *s = stream_find(c, id);
    if (!s || s->rx_done) return MQ_CLOSED;
    s->rx_done = 1;
    if (s->kept) { stream_settle(c, s); return MQ_OK; }
    s->ev_readable = 0;
    unmark_idle(c, s);
    discard_unread(c, s);
    if (!s->gone && !s->rx_reset) ngtcp2_conn_shutdown_stream_read(c->q, 0, id, code);
    stream_settle(c, s);
    return MQ_OK;
}
