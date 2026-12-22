/* runtime/march_https.h — HTTPS configuration for the stdlib HTTP server.
 *
 * HttpServer.listen sets this process-global configuration through the
 * builtins below, then calls the existing march_http_server_listen, which
 * reads it. One HTTPS server per process (the spec's non-goal). The
 * certificate itself lives in march_tls_server.c's slot.
 * Design: specs/2026-11-05-https-server-design.md. */
#ifndef MARCH_HTTPS_H
#define MARCH_HTTPS_H

#include <stddef.h>
#include <stdint.h>

/* An extra listener (HttpServer.listener / plain_listener), beside the main
 * port listen() is given.  At most MARCH_HTTP_MAX_LISTENERS; the stdlib
 * refuses more before any is added. */
#define MARCH_HTTP_MAX_LISTENERS 8
typedef struct {
    int      port;
    int      tls;           /* 1: TLS with the server's certificate */
    uint32_t protos;        /* ALPN list, MTS_PROTOS packing; 0 = [http/1.1] */
    void    *pipeline;      /* its pipeline closure (owned) */
} march_http_listener_t;

typedef struct {
    int   tls;              /* 1 once tls_configure succeeded */
    int   handshake_secs;   /* TLS handshake deadline */
    int   header_secs;      /* first byte -> end of headers */
    int   progress_secs;    /* body read / response write without progress */
    int   idle_secs;        /* keep-alive idle (from listen's idle_timeout) */
    int   poll_secs;        /* certificate file poll interval; 0 = off */
    int   wait_for_cert;    /* bootstrap: missing files are not fatal */
    int   files;            /* the certificate came from files (pollable) */
    uint32_t main_protos;   /* the main listener's ALPN list; 0 = [http/1.1] */
    int   nlisteners;       /* extra listeners in use */
    march_http_listener_t listeners[MARCH_HTTP_MAX_LISTENERS];
    int64_t max_request;    /* bytes one request (headers + body) may take;
                               HttpServer.max_request_bytes, default 32 MiB */
} march_https_config_t;

/* Default for max_request: what both servers hard-coded before it was
 * configurable. */
#define MARCH_HTTP_MAX_REQUEST_DEFAULT ((int64_t)32 * 1024 * 1024)

extern march_https_config_t g_march_https;   /* defaults: see march_https.c */

/* kind 0 = files (a, b are paths), 1 = PEM text. Result(Int, String). */
void   *march_http_server_tls_configure(int64_t kind, void *a, void *b,
                                        int64_t poll_secs, int64_t wait_for_cert);
void    march_http_server_set_timeouts(int64_t handshake_secs, int64_t header_secs,
                                       int64_t progress_secs);
void   *march_http_server_reload_tls(int64_t kind, void *a, void *b);
/* Add an extra listener on [port]: [tls] 1 serves TLS with the server's
 * certificate, [protos] is its ALPN list (MTS_PROTOS packing, 0 = HTTP/1.1).
 * plain_listener(port, pipeline) is add_listener(port, 0, 0, pipeline). */
void    march_http_server_add_listener(int64_t port, int64_t tls, int64_t protos, void *pipeline);
void    march_http_server_plain_listener(int64_t port, void *pipeline);
/* Extra listeners that are TLS (0..nlisteners). */
int     march_https_tls_listeners(void);
/* HttpServer.max_request_bytes: n > 0 sets the per-request cap. */
void    march_http_server_set_max_request(int64_t n);
/* HttpServer.protocols: the main listener's protocol list (MTS_PROTOS
 * packing; 0 = [http/1.1]). */
void    march_http_server_set_main_protocols(int64_t protos);
/* The cap both servers enforce: MARCH_HTTP_MAX_REQUEST_BYTES when set to a
 * positive integer (an operator override, read once), else max_request. */
size_t  march_http_max_request(void);
int64_t march_http_conn_is_tls(int64_t fd);
/* 1 when the live connection on fd speaks HTTP/2 (HttpServer.http_version). The
 * event loop sets it when it starts a connection's HTTP/2 engine and clears
 * it before the fd is closed. */
int64_t march_http_conn_is_h2(int64_t fd);
void    march_http_conn_set_h2(int fd, int on);

/* WebSocket handoff of a connection that may be TLS (march_http.c). The
 * WsSocket Int for fd and its session (s may be NULL for plain), and the
 * teardown that closes it once no WebSocket operation is using the fd. */
typedef struct march_tls_session march_tls_session_t;
int64_t march_ws_sock_value(int fd, march_tls_session_t *s);
void    march_ws_tls_teardown(int fd, march_tls_session_t *s);
void    march_ws_send_101(int64_t v, const char *key, size_t key_len);

/* The WsSocket handed to a WebSocket handler: WsSocket(box), the box a
 * TCP_BORROWED handle over the WsSocket value v (march_ws_sock_value). A
 * borrowed box never closes the descriptor: the server owns it. *box_out is
 * a reference of the caller's own; after the handler returns, the caller
 * passes it to march_ws_sock_done, which closes the box (a task still holding
 * the WsSocket then gets no further access to the connection, whose fd the
 * server is about to close and the OS may reuse) and drops the reference. */
void   *march_ws_sock_new(int64_t v, void **box_out);
void    march_ws_sock_done(void *box);

/* Called by march_http_server_listen: starts the certificate file poller
 * (once) for a TlsFiles server with a nonzero poll interval. */
void    march_https_on_listen(void);

/* 1 while an HTTPS server waits for its first certificate (bootstrap mode:
 * tls_wait_for_cert and no pair installed yet); its HTTPS listener is
 * bound once this turns 0. */
int     march_https_awaiting_cert(void);

#endif
