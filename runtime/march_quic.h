/* runtime/march_quic.h — the builtins behind stdlib/quic.march (march_quic.c).
 *
 * An endpoint, connection or stream is the raw value of a handle box of kind
 * MARCH_HANDLE_QUIC_*.  Those that can fail return a March Result whose error
 * is (kind, code, message); [timeout_ms] 0 does not wait and a negative one
 * waits for ever. */
#ifndef MARCH_QUIC_H
#define MARCH_QUIC_H

#include <stdint.h>

/* [files]: cert and key are paths, not PEM text.  [options]: List(Int), in the
 * order of stdlib/quic.march's options_list. */
void   *march_quic_listen(void *host, int64_t port, void *cert, void *key, int64_t files, void *alpn, void *options);
void   *march_quic_connect(void *host, int64_t port, int64_t trust_mode, void *trust, void *alpn, void *options);
void   *march_quic_accept(int64_t endpoint, int64_t timeout_ms);
int64_t march_quic_local_port(int64_t endpoint);
void    march_quic_close_endpoint(int64_t endpoint, int64_t drain_ms);

/* The raw value of a stream is that of both its handles. */
void   *march_quic_open(int64_t conn, int64_t uni, int64_t timeout_ms);
void   *march_quic_accept_stream(int64_t conn, int64_t uni, int64_t timeout_ms);
void   *march_quic_conn_info(int64_t conn);
void   *march_quic_stats(int64_t conn);
void    march_quic_close(int64_t conn, int64_t code, void *reason);

void   *march_quic_write(int64_t stream, void *data, int64_t timeout_ms);
void   *march_quic_finish(int64_t stream);
void    march_quic_reset(int64_t stream, int64_t code);
void   *march_quic_read(int64_t stream, int64_t max, int64_t timeout_ms);
void    march_quic_stop(int64_t stream, int64_t code);

#endif
