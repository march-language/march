/* runtime/march_tls_session.c — one server-side TLS session on memory BIOs.
 * See march_tls_session.h for the contract. */

#include "march_tls_session.h"

#include <openssl/buffer.h>
#include <openssl/err.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct march_tls_session {
    SSL  *ssl;
    BIO  *rbio;          /* ciphertext in  (owned by ssl) */
    BIO  *wbio;          /* ciphertext out (owned by ssl) */
    int   established;
    _Atomic int refs;    /* the owner's + each in-flight registry lookup's */
    uint32_t gen;        /* unique per process, never 0 */
    pthread_mutex_t lock;
    /* WebSocket state, under [lock] (see "WebSocket" below). */
    int   ws;            /* handed to a WebSocket handler */
    int   closed;        /* its server is closing it */
    int   fd_users;      /* WebSocket operations touching the fd right now */
    int   muted;         /* nothing more may be sent: the stream was cut */
    uint32_t protos;     /* ALPN: the listener's list (MTS_PROTOS), 0 = [HTTP1] */
    char  err[256];
};

/* ── ALPN ────────────────────────────────────────────────────────────────
 * The server context is shared by every listener, so its one callback finds
 * the listener's list through the SSL: ex_data pointing back at the session. */
static int g_mts_ex_index = -1;
static pthread_once_t g_mts_ex_once = PTHREAD_ONCE_INIT;
static void mts_ex_init(void) { g_mts_ex_index = SSL_get_ex_new_index(0, NULL, NULL, NULL, NULL); }

static const char *proto_wire(uint32_t id, unsigned char *len) {
    switch (id) {
    case MTS_PROTO_HTTP1: *len = 8; return "http/1.1";
    case MTS_PROTO_H2:    *len = 2; return "h2";
    default:              *len = 0; return NULL;
    }
}

void mts_set_protocols(march_tls_session_t *s, uint32_t protos) {
    s->protos = protos;
}

/* RFC 9113 §9.2: over TLS 1.2, HTTP/2 needs an ephemeral key exchange and an
 * AEAD cipher; everything else is on Appendix A's prohibited list.  All of
 * TLS 1.3 qualifies.  OpenSSL runs the ALPN callback after it has chosen the
 * cipher, for exactly this check. */
static int tls_fit_for_h2(SSL *ssl) {
    if (SSL_version(ssl) >= TLS1_3_VERSION) return 1;
    const SSL_CIPHER *k = SSL_get_pending_cipher(ssl);
    if (!k) k = SSL_get_current_cipher(ssl);
    if (!k || !SSL_CIPHER_is_aead(k)) return 0;
    int kx = SSL_CIPHER_get_kx_nid(k);
    return kx == NID_kx_ecdhe || kx == NID_kx_dhe;
}

int mts_alpn_select_cb(SSL *ssl, const unsigned char **out, unsigned char *outlen,
                       const unsigned char *in, unsigned int inlen, void *arg) {
    (void)arg;
    pthread_once(&g_mts_ex_once, mts_ex_init);
    const march_tls_session_t *s = g_mts_ex_index >= 0 ? SSL_get_ex_data(ssl, g_mts_ex_index) : NULL;
    uint32_t protos = s && s->protos ? s->protos : MTS_PROTOS(MTS_PROTO_HTTP1, 0);
    int has_http1 = 0;
    for (uint32_t p = protos; p; p >>= 4) {
        uint32_t id = p & 0xf;
        if (id == MTS_PROTO_HTTP1) has_http1 = 1;
        unsigned char wl;
        const char *w = proto_wire(id, &wl);
        if (!w) continue;
        if (id == MTS_PROTO_H2 && !tls_fit_for_h2(ssl)) continue;   /* HTTP/1.1, or a refusal */
        /* The client's list: length-prefixed names; a name running past
         * the end ends the walk (OpenSSL checks the list too). */
        for (unsigned int i = 0; i < inlen; ) {
            unsigned int n = in[i];
            if (n == 0 || i + 1 + n > inlen) break;
            if (n == wl && memcmp(in + i + 1, w, wl) == 0) {
                *out = in + i + 1;
                *outlen = (unsigned char)n;
                return SSL_TLSEXT_ERR_OK;
            }
            i += 1 + n;
        }
    }
    /* Nothing in common.  A listener that speaks HTTP/1.1 serves it without
     * ALPN (a client may not have offered http/1.1 by name); one that does
     * not must refuse rather than speak a protocol the client did not ask
     * for. */
    return has_http1 ? SSL_TLSEXT_ERR_NOACK : SSL_TLSEXT_ERR_ALERT_FATAL;
}

uint32_t mts_protocol(const march_tls_session_t *s) {
    const unsigned char *p = NULL;
    unsigned int n = 0;
    SSL_get0_alpn_selected(s->ssl, &p, &n);
    if (n == 8 && memcmp(p, "http/1.1", 8) == 0) return MTS_PROTO_HTTP1;
    if (n == 2 && memcmp(p, "h2", 2) == 0) return MTS_PROTO_H2;
    return 0;
}

/* A memory BIO's buffer only grows: after a large response it would hold its
 * peak size for the rest of the connection. Replaced once drained and big. */
#define MTS_BIO_KEEP_MAX (256 * 1024)

static size_t bio_capacity(BIO *b) {
    BUF_MEM *bm = NULL;
    BIO_get_mem_ptr(b, &bm);
    return bm ? bm->max : 0;
}

/* Record the reason for a failure: the OpenSSL error queue if it has one,
 * else the SSL_get_error code. Clears the thread's queue either way, so a
 * later session on this thread never reads a stale error. */
static void set_error(march_tls_session_t *s, int ssl_err) {
    unsigned long e = ERR_get_error();
    if (e != 0)
        ERR_error_string_n(e, s->err, sizeof s->err);
    else
        snprintf(s->err, sizeof s->err, "TLS error (SSL_get_error %d)", ssl_err);
    ERR_clear_error();
}

march_tls_session_t *mts_new_server(SSL_CTX *ctx) {
    if (!ctx) return NULL;
    march_tls_session_t *s = calloc(1, sizeof *s);
    if (!s) return NULL;
    s->ssl = SSL_new(ctx);
    s->rbio = BIO_new(BIO_s_mem());
    s->wbio = BIO_new(BIO_s_mem());
    if (!s->ssl || !s->rbio || !s->wbio) {
        /* The BIOs are not attached yet, so SSL_free leaves them to us. */
        SSL_free(s->ssl);
        BIO_free(s->rbio);
        BIO_free(s->wbio);
        free(s);
        ERR_clear_error();
        return NULL;
    }
    /* An empty memory BIO reports "retry" rather than EOF, which maps to
     * SSL_ERROR_WANT_READ: exactly "need more ciphertext". */
    BIO_set_mem_eof_return(s->rbio, -1);
    SSL_set_bio(s->ssl, s->rbio, s->wbio);
    SSL_set_accept_state(s->ssl);
    pthread_once(&g_mts_ex_once, mts_ex_init);
    if (g_mts_ex_index >= 0) SSL_set_ex_data(s->ssl, g_mts_ex_index, s);
    pthread_mutex_init(&s->lock, NULL);
    static _Atomic uint32_t next_gen;
    uint32_t g;
    do { g = atomic_fetch_add(&next_gen, 1) + 1; } while (g == 0);
    s->gen = g;
    atomic_store(&s->refs, 1);
    return s;
}

void mts_retain(march_tls_session_t *s) { atomic_fetch_add(&s->refs, 1); }

uint32_t mts_gen(const march_tls_session_t *s) { return s->gen; }

void mts_free(march_tls_session_t *s) {
    if (!s || atomic_fetch_sub(&s->refs, 1) != 1) return;
    SSL_free(s->ssl);            /* frees both BIOs */
    pthread_mutex_destroy(&s->lock);
    free(s);
}

int mts_feed(march_tls_session_t *s, const void *buf, size_t n) {
    if (n == 0) return 0;
    if (n > (size_t)0x7fffffff) return -1;
    return BIO_write(s->rbio, buf, (int)n) == (int)n ? 0 : -1;
}

mts_rc mts_handshake(march_tls_session_t *s) {
    if (s->established) return MTS_DONE;
    int r = SSL_do_handshake(s->ssl);
    if (r == 1) { s->established = 1; return MTS_DONE; }
    int e = SSL_get_error(s->ssl, r);
    if (e == SSL_ERROR_WANT_READ || e == SSL_ERROR_WANT_WRITE) return MTS_NEED_INPUT;
    set_error(s, e);
    return MTS_FAIL;
}

int mts_is_established(const march_tls_session_t *s) { return s->established; }

mts_rc mts_read(march_tls_session_t *s, void *out, size_t cap, size_t *got) {
    *got = 0;
    if (!s->established) {
        mts_rc h = mts_handshake(s);
        if (h != MTS_DONE) return h;
    }
    while (*got < cap) {
        size_t k = 0;
        int r = SSL_read_ex(s->ssl, (char *)out + *got, cap - *got, &k);
        if (r == 1) { *got += k; continue; }
        int e = SSL_get_error(s->ssl, r);
        if (e == SSL_ERROR_WANT_READ || e == SSL_ERROR_WANT_WRITE) {
            if (BIO_ctrl_pending(s->rbio) == 0 && bio_capacity(s->rbio) > MTS_BIO_KEEP_MAX) {
                BIO *nb = BIO_new(BIO_s_mem());
                if (nb) {
                    BIO_set_mem_eof_return(nb, -1);
                    SSL_set0_rbio(s->ssl, nb);        /* frees the old one */
                    s->rbio = nb;
                }
            }
            return *got > 0 ? MTS_DONE : MTS_NEED_INPUT;
        }
        if (e == SSL_ERROR_ZERO_RETURN)
            return *got > 0 ? MTS_DONE : MTS_EOF;
        if (*got > 0) { ERR_clear_error(); return MTS_DONE; }
        set_error(s, e);
        return MTS_FAIL;
    }
    return MTS_DONE;
}

int mts_write(march_tls_session_t *s, const void *buf, size_t n) {
    size_t off = 0;
    while (off < n) {
        size_t w = 0;
        int r = SSL_write_ex(s->ssl, (const char *)buf + off, n - off, &w);
        if (r != 1) { set_error(s, SSL_get_error(s->ssl, r)); return -1; }
        off += w;
    }
    return 0;
}

size_t mts_out_len(march_tls_session_t *s) { return BIO_ctrl_pending(s->wbio); }

size_t mts_take_out(march_tls_session_t *s, void *buf, size_t cap) {
    if (cap == 0) return 0;
    if (cap > (size_t)0x7fffffff) cap = 0x7fffffff;
    int r = BIO_read(s->wbio, buf, (int)cap);
    if (BIO_ctrl_pending(s->wbio) == 0 && bio_capacity(s->wbio) > MTS_BIO_KEEP_MAX) {
        BIO *nb = BIO_new(BIO_s_mem());
        if (nb) {
            SSL_set0_wbio(s->ssl, nb);                /* frees the old one */
            s->wbio = nb;
        }
    }
    return r > 0 ? (size_t)r : 0;
}

size_t mts_buffer_capacity(march_tls_session_t *s) {
    return bio_capacity(s->rbio) + bio_capacity(s->wbio);
}

int mts_has_input(march_tls_session_t *s) {
    return SSL_pending(s->ssl) > 0 || BIO_ctrl_pending(s->rbio) > 0;
}

void mts_shutdown(march_tls_session_t *s) {
    if (s->established) {
        if (SSL_shutdown(s->ssl) < 0) ERR_clear_error();
    }
}

const char *mts_error(const march_tls_session_t *s) { return s->err; }

void mts_lock(march_tls_session_t *s)        { pthread_mutex_lock(&s->lock); }
void mts_unlock(march_tls_session_t *s)      { pthread_mutex_unlock(&s->lock); }

/* ── WebSocket ─────────────────────────────────────────────────────────── */
/* These lock internally. A WebSocket handler and other tasks may use the
 * session at once; [fd_users] counts the operations that are touching the
 * socket, so the server that closes the connection (mts_ws_close, then
 * shutdown(2), then waiting for mts_ws_fd_busy to clear) never closes an fd
 * that a send or recv is still using, and no operation starts after it.
 * Frames are encrypted and sent by the socket's send queue
 * (runtime/march_http.c, ws_sendq_t), which calls mts_lock / mts_write /
 * mts_take_out itself, always while holding its own mutex first. */

void mts_ws_begin(march_tls_session_t *s) {
    pthread_mutex_lock(&s->lock);
    s->ws = 1;
    pthread_mutex_unlock(&s->lock);
}

int mts_ws_enter(march_tls_session_t *s) {
    pthread_mutex_lock(&s->lock);
    int ok = s->ws && !s->closed;
    if (ok) s->fd_users++;
    pthread_mutex_unlock(&s->lock);
    return ok;
}

void mts_ws_leave(march_tls_session_t *s) {
    pthread_mutex_lock(&s->lock);
    s->fd_users--;
    pthread_mutex_unlock(&s->lock);
}

void mts_ws_close(march_tls_session_t *s) {
    pthread_mutex_lock(&s->lock);
    s->closed = 1;
    pthread_mutex_unlock(&s->lock);
}

/* The WebSocket's send queue dropped or cut TLS records: the stream has a
 * gap, so its server must send nothing more on it (no close_notify). */
void mts_ws_mute(march_tls_session_t *s) {
    pthread_mutex_lock(&s->lock);
    s->muted = 1;
    pthread_mutex_unlock(&s->lock);
}

int mts_ws_muted(march_tls_session_t *s) {
    pthread_mutex_lock(&s->lock);
    int m = s->muted;
    pthread_mutex_unlock(&s->lock);
    return m;
}

int mts_ws_fd_busy(march_tls_session_t *s) {
    pthread_mutex_lock(&s->lock);
    int busy = s->fd_users > 0;
    pthread_mutex_unlock(&s->lock);
    return busy;
}
