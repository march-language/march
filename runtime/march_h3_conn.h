/* runtime/march_h3_conn.h — one HTTP/3 server connection (RFC 9114).
 *
 * The protocol engine between a QUIC connection (march_quic_engine.h) and the
 * handlers, on nghttp3.  Like march_h2_conn, it does no I/O, reads no clock and
 * touches no March heap, and it speaks the same requests and responses, so
 * whoever serves HTTP/2 can serve this.
 *
 * The host feeds datagrams to the QUIC endpoint.  For the connection that got
 * one, or that mq_tick returned, it calls march_h3_conn_run, takes requests
 * from march_h3_conn_next_request, answers them with march_h3_conn_respond,
 * and then sends what mq_conn_send has.  The endpoint's ALPN must have chosen
 * "h3", and the endpoint must let the peer open at least 3 unidirectional
 * streams.
 *
 * Differences from HTTP/2 worth knowing:
 * - A malformed request ends the whole connection (H3_MESSAGE_ERROR), not only
 *   its stream: nghttp3 does so, and RFC 9114 §8 allows it.
 * - A client may not make a stream wait for the header compression of another
 *   (SETTINGS_QPACK_BLOCKED_STREAMS is 0), so undecodable requests are never
 *   held in memory.  The cost is a few header bytes in a client's first round
 *   trip.
 *
 * Not thread-safe: it uses the mq_conn_t, so its caller holds that
 * connection's lock, or is the only thread.  Times are the engine's
 * nanoseconds.  Plan: specs/plans/2026-12-28-quic-slice6-http3.md. */
#ifndef MARCH_H3_CONN_H
#define MARCH_H3_CONN_H

#include "march_h2_conn.h"     /* march_h2_request_t, march_h2_field_t */
#include "march_quic_engine.h"

#include <stddef.h>
#include <stdint.h>

typedef struct march_h3_conn march_h3_conn_t;

typedef struct {
    size_t   max_request_bytes;   /* one request's header list + body */
    size_t   max_header_list;     /* decoded, RFC 9114 §4.2.2 counting: over it is a 431, and
                                   * over 4 times it a reset (H3_EXCESSIVE_LOAD) */
    size_t   max_header_fields;
    uint32_t max_streams;         /* the endpoint's max_streams_bidi */
    /* Request bodies held at once.  At this much, only the oldest unfinished
     * request is read; the others wait in QUIC's flow control.  What waits there uses up the
     * connection's window, so the endpoint's conn_window has to be at least
     * max_streams_bidi * stream_window, or the waiting ones can stop the oldest. */
    size_t   max_bodies;
    size_t   max_output;          /* response bytes waiting above which no new handler should start */
    /* 0 turns one off.  header_ns: from a request stream's start to the end of
     * its headers.  progress_ns: a request body, or a response the peer takes
     * nothing of; expiry resets the stream.  After march_h3_conn_shutdown also
     * how long the peer has to acknowledge the last responses.  idle_ns: no request open; only a
     * new one ends it, whatever else the peer sends. */
    uint64_t header_ns, progress_ns, idle_ns;
} march_h3_config_t;

/* The limits march_h2_config_default sets, and no timeouts. */
void march_h3_config_default(march_h3_config_t *cfg, size_t max_request_bytes);

/* HTTP/3 on [q], whose handshake is complete.  [q] stays the host's: it frees
 * it, after this.  NULL: out of memory. */
march_h3_conn_t *march_h3_conn_new(const march_h3_config_t *cfg, mq_conn_t *q, uint64_t now);
void             march_h3_conn_free(march_h3_conn_t *c);

/* Handle everything [q] has to report.  After it, take requests and send. */
void march_h3_conn_run(march_h3_conn_t *c, uint64_t now);

/* The next complete request, or NULL.  The caller owns it (march_h2_request_free)
 * and answers its stream with march_h3_conn_respond or march_h3_conn_reset. */
march_h2_request_t *march_h3_conn_next_request(march_h3_conn_t *c);

/* As march_h2_conn_respond, down to which header fields it drops and adds. */
int  march_h3_conn_respond(march_h3_conn_t *c, uint64_t stream_id, int status,
                           const march_h2_field_t *fields, size_t nfields,
                           const uint8_t *body, size_t body_len, int head_only, uint64_t now);
/* Give up on [stream_id]: H3_INTERNAL_ERROR to the peer. */
void march_h3_conn_reset(march_h3_conn_t *c, uint64_t stream_id, uint64_t now);

/* Take no new requests (GOAWAY); those that have arrived are answered. */
void march_h3_conn_shutdown(march_h3_conn_t *c, uint64_t now);
/* Nothing is left to do: the QUIC connection is over, or it is shut down and
 * the peer has every response.  In the second case it has been closed
 * (H3_NO_ERROR): send what mq_conn_send has.  Then free it. */
int  march_h3_conn_done(march_h3_conn_t *c, uint64_t now);

uint32_t march_h3_conn_open_streams(const march_h3_conn_t *c);
/* Response bytes not yet given to QUIC reach cfg.max_output: start no handler. */
int      march_h3_conn_output_full(const march_h3_conn_t *c);

/* When the next timeout above is due, or MQ_NEVER.  QUIC's own deadlines are
 * the endpoint's (mq_endpoint_deadline). */
uint64_t march_h3_conn_deadline(const march_h3_conn_t *c);
void     march_h3_conn_tick(march_h3_conn_t *c, uint64_t now);

#endif
