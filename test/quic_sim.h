/* A QUIC client and server in one process, joined by a simulated link.
 *
 * Used by test_quic_tls.c to exercise the vendored ngtcp2 and its OpenSSL
 * backend.  The clock is an input and loss, duplication and jitter come from a
 * seed, so a failing run replays exactly (keys and connection ids still come
 * from OpenSSL's random generator). */
#ifndef MARCH_TEST_QUIC_SIM_H
#define MARCH_TEST_QUIC_SIM_H

#include <stddef.h>
#include <stdint.h>
#include <ngtcp2/ngtcp2.h>
#include <ngtcp2/ngtcp2_crypto.h>
#include <ngtcp2/ngtcp2_crypto_ossl.h>
#include <openssl/ssl.h>

typedef struct {
  ngtcp2_conn *conn; /* NULL until the server accepts */
  SSL *ssl;
  ngtcp2_crypto_ossl_ctx *octx;
  ngtcp2_crypto_conn_ref ref;
  int is_server;
  int hs_done;
  int fin;            /* the peer's FIN has been seen */
  int err;            /* first ngtcp2 error, 0 if none */
  uint64_t err_ms;    /* when, in simulated ms from the start of the run */
  uint64_t peer_code; /* error code in the peer's CONNECTION_CLOSE */
  uint64_t rx_bytes;
} qs_ep;

typedef struct {
  uint64_t seed;
  int loss_pct, dup_pct; /* applied to each datagram, both ways */
  int drop_from_server;  /* nothing the server sends arrives */
  size_t send_bytes;     /* client to server on one stream, then FIN; at most
                            QS_MAX_SEND; 0: handshake only */
  int update_key;        /* the client starts a key update after a third */
  long max_events;       /* stop after this many; -1: no limit */
  uint64_t idle_ms;      /* idle timeout of both ends; 0: 60 s */
  const char *alpn;      /* what the client offers; NULL: "march" */
  SSL_SESSION *resume;
} qs_opts;

#define QS_MAX_SEND ((size_t)1 << 20)

typedef struct {
  int done; /* server saw FIN with every byte right, or (send_bytes == 0) both
               handshakes completed */
  uint64_t elapsed_ms; /* simulated */
  long datagrams;
  long server_retries; /* server connections ngtcp2 said to forget */
  size_t updated_at;   /* bytes the client had sent when it switched keys: the
                          server needs the new keys to read the rest.  SIZE_MAX:
                          it never switched */
} qs_result;

/* A server context with a fresh self-signed P-256 certificate for localhost.
 * extra_names pads it with that many more DNS names.  groups NULL: March's. */
SSL_CTX *qs_server_ctx(int extra_names, const char *groups);
SSL_CTX *qs_client_ctx(int verify_peer);

/* Run one connection.  Both ends are overwritten; free them with qs_ep_free. */
qs_result qs_run(qs_ep *client, qs_ep *server, SSL_CTX *cctx, SSL_CTX *sctx,
                 const qs_opts *o);

/* Hand one datagram to a server, creating its connection if it is a valid
 * first one. */
enum {
  QS_USED,
  QS_IGNORED, /* not a first datagram, or the connection is over */
  QS_DROPPED, /* it reached a connection, which ngtcp2 said to forget */
};
int qs_server_datagram(qs_ep *server, SSL_CTX *sctx, const uint8_t *p, size_t n);

void qs_ep_free(qs_ep *e);

#endif
