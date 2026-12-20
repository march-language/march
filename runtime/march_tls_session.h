/* runtime/march_tls_session.h — one server-side TLS session on memory BIOs.
 *
 * The session never touches a socket: the caller feeds it ciphertext it
 * received (mts_feed), takes the ciphertext it must send (mts_take_out), and
 * reads/writes plaintext in between. Both HTTP server modes drive it from
 * their own socket I/O, so blocking, parking and deadlines stay theirs.
 *
 * Functions never lock internally. A caller that shares a session between
 * threads (a WebSocket handler and a pushing task) wraps calls in
 * mts_lock/mts_unlock. No March heap is used.
 * Design: specs/2026-11-05-https-server-design.md. */
#ifndef MARCH_TLS_SESSION_H
#define MARCH_TLS_SESSION_H

#include <stddef.h>
#include <stdint.h>
#include <openssl/ssl.h>

typedef struct march_tls_session march_tls_session_t;

typedef enum {
    MTS_DONE       =  0,   /* progress made / handshake complete */
    MTS_NEED_INPUT =  1,   /* nothing more without more ciphertext */
    MTS_EOF        =  2,   /* peer sent close_notify */
    MTS_FAIL       = -1    /* protocol error; see mts_error */
} mts_rc;

march_tls_session_t *mts_new_server(SSL_CTX *ctx);   /* NULL on failure; takes its own ref on ctx */

/* Application protocols (ALPN).  A listener accepts a list of protocols,
 * most preferred first, packed as 4-bit ids from the low nibble up
 * (MTS_PROTOS(a, b) = a preferred, then b).  0 means [HTTP1], the behaviour
 * before listeners carried a list. */
#define MTS_PROTO_HTTP1 1u
#define MTS_PROTO_H2    2u
#define MTS_PROTOS(a, b) ((uint32_t)(a) | ((uint32_t)(b) << 4))
/* Set the list this session's listener accepts; call before the handshake. */
void   mts_set_protocols(march_tls_session_t *s, uint32_t protos);
/* The server context's ALPN callback (SSL_CTX_set_alpn_select_cb): picks the
 * first protocol of the session's list that the client offers (the server's
 * order wins).  No match: no ALPN (served as HTTP/1.1) when the list has
 * HTTP1, else the handshake fails with no_application_protocol.  Works on
 * any SSL with no session attached as [HTTP1]. */
int    mts_alpn_select_cb(SSL *ssl, const unsigned char **out, unsigned char *outlen,
                          const unsigned char *in, unsigned int inlen, void *arg);
/* The protocol agreed during the handshake (MTS_PROTO_*), 0 when none was
 * (the client sent no ALPN, or none matched an [HTTP1, ...] list). */
uint32_t mts_protocol(const march_tls_session_t *s);
/* A session starts with one reference (its server connection's); mts_free
 * drops one, and the last one frees it. mts_retain takes another (a
 * registry lookup does, so a session never disappears under a WebSocket
 * operation that found it). */
void   mts_free(march_tls_session_t *s);
void   mts_retain(march_tls_session_t *s);
uint32_t mts_gen(const march_tls_session_t *s);       /* unique per process, never 0 */
int    mts_feed(march_tls_session_t *s, const void *buf, size_t n);  /* 0 ok, -1 fail */
mts_rc mts_handshake(march_tls_session_t *s);
int    mts_is_established(const march_tls_session_t *s);
mts_rc mts_read(march_tls_session_t *s, void *out, size_t cap, size_t *got);
int    mts_write(march_tls_session_t *s, const void *buf, size_t n); /* 0 = whole buffer, -1 fail */
size_t mts_out_len(march_tls_session_t *s);
size_t mts_take_out(march_tls_session_t *s, void *buf, size_t cap);
int    mts_has_input(march_tls_session_t *s);
void   mts_shutdown(march_tls_session_t *s);
const char *mts_error(const march_tls_session_t *s);
size_t mts_buffer_capacity(march_tls_session_t *s);   /* bytes the BIOs hold allocated (tests) */

/* WebSocket (wss://) state; these lock internally (march_tls_session.c). */
void mts_ws_begin(march_tls_session_t *s);
int  mts_ws_enter(march_tls_session_t *s);   /* 1: usable, now counted as touching the fd */
void mts_ws_leave(march_tls_session_t *s);
void mts_ws_close(march_tls_session_t *s);   /* no WebSocket operation starts after this */
int  mts_ws_fd_busy(march_tls_session_t *s);
void mts_ws_mute(march_tls_session_t *s);    /* the stream was cut: send nothing more */
int  mts_ws_muted(march_tls_session_t *s);

void mts_lock(march_tls_session_t *s);
void mts_unlock(march_tls_session_t *s);

#endif
