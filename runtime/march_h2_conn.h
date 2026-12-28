/* runtime/march_h2_conn.h — one HTTP/2 server connection (RFC 9113).
 *
 * The protocol engine between the bytes and the handlers.  It does no I/O
 * and touches no March heap: the event loop feeds it the plaintext it reads
 * (after TLS, or straight off a cleartext socket) and takes back the bytes
 * to send.  In between it keeps the connection's state: the preface and
 * SETTINGS exchange, the stream table and each stream's state, HPACK in both
 * directions, the flow-control windows, and the checks that turn a request
 * into something the HTTP/1.1-shaped Conn can carry safely (RFC 9113 §8.2,
 * §8.3).
 *
 * Requests come out whole (headers and body), in the order their streams
 * finished, from march_h2_conn_next_request.  A response goes in whole
 * through march_h2_conn_respond; its DATA is sent as the peer's windows
 * allow, and the rest waits on the stream for a WINDOW_UPDATE.
 *
 * Not thread-safe: the event loop thread that owns the connection is the
 * only caller.  Design: specs/plans/http2-http3-udp-plan.md, Part 2, 2A.
 */
#ifndef MARCH_H2_CONN_H
#define MARCH_H2_CONN_H

#include "march_h2_frame.h"
#include "march_hpack.h"

#include <stddef.h>
#include <stdint.h>

typedef struct march_h2_conn march_h2_conn_t;

typedef struct {
    uint32_t max_concurrent_streams;   /* SETTINGS_MAX_CONCURRENT_STREAMS we send */
    uint32_t initial_window;           /* our SETTINGS_INITIAL_WINDOW_SIZE (stream receive window) */
    uint32_t connection_window;        /* our connection receive window */
    size_t   max_request_bytes;        /* one request's header list + body (max_request_bytes) */
    size_t   max_header_list;          /* decoded header list, §6.5.2 counting */
    size_t   max_header_fields;
    size_t   max_header_block;         /* encoded block, HEADERS + CONTINUATIONs */
    uint32_t max_continuations;        /* CONTINUATION frames in one block */
    int      tls;                      /* the transport: :scheme must be https (1) or http (0) */
    size_t   max_output;               /* queued output above which no new handler should start */
    /* Floods.  Each max_* is how many of that event a connection may make in
     * a burst; the allowance refills at max_* per flood_window_ms.  One more
     * is GOAWAY(ENHANCE_YOUR_CALM), and the connection is finished. */
    int64_t  flood_window_ms;
    uint32_t max_resets;               /* RST_STREAMs, by either side (CVE-2023-44487, CVE-2025-8671) */
    uint32_t max_priority;             /* PRIORITY; a new stream earns two back (CVE-2019-9513) */
    uint32_t max_settings;             /* SETTINGS, not acks (CVE-2019-9515) */
    uint32_t max_empty;                /* frames that carry nothing and end nothing (CVE-2019-9518) */
    uint32_t max_tiny_updates;         /* WINDOW_UPDATEs under 128 bytes; an answer earns two back (CVE-2019-9511) */
    /* Replies the peer can provoke (acks, RST_STREAM, WINDOW_UPDATE, our own
     * 4xx answers) waiting unsent at once (CVE-2019-9512, 9514, 9515). */
    uint32_t max_control_queued;
    /* Timeouts in milliseconds; 0 turns one off.  header_ms: the preface and
     * first SETTINGS, and a header block left open (CONTINUATION).
     * progress_ms: each request body still arriving (expiry resets that
     * stream), and queued output that stops shrinking (the connection is
     * closed).  idle_ms: no stream open; only a new stream ends it. */
    int64_t  header_ms, progress_ms, idle_ms;
    int64_t (*now_ms)(void);           /* the clock (NULL: CLOCK_MONOTONIC) */
    int      no_reuse;                 /* tests: decode and encode every header block afresh */
} march_h2_config_t;

/* The defaults above, for a request cap of [max_request_bytes]: the
 * connection receive window is that cap (the body budget: request bodies
 * held at once, credited back as each stream is answered), max_output is
 * 4 MiB, and no timeouts. */
void march_h2_config_default(march_h2_config_t *cfg, size_t max_request_bytes, int tls);

/* One header field of a request or response.  Not NUL-terminated. */
typedef struct {
    const char *name;
    size_t      name_len;
    const char *value;
    size_t      value_len;
} march_h2_field_t;

/* What a request's header block said, apart from its path.  Clients send the
 * same block over and over, so the connection keeps the last few and every
 * request that repeats one shares it.  Counted by [refs]; owned by the
 * connection's thread. */
typedef struct {
    uint32_t          refs;
    const char       *method;   size_t method_len;
    const char       *path;     size_t path_len;   /* set only while the block itself fixes it */
    march_h2_field_t *fields;   size_t nfields;
    int               head;
    int               has_cl;
    uint64_t          content_length;
    size_t            list_bytes;     /* §6.5.2 counting, without the path's own bytes */
    int               kept;           /* the connection holds it: worth building [user] */
    /* For the caller: something built from this, and how to release it. */
    void             *user;
    void            (*user_free)(void *);
} march_h2_head_t;

/* A request, validated.  Strings live until march_h2_request_free.  Header names are lowercase (HTTP/2 requires it);
 * :authority is the first `host` field, pseudo-headers are not in [fields],
 * and split cookie fields are one field joined with "; ". */
typedef struct march_h2_request {
    struct march_h2_request *next;
    uint64_t          stream_id; /* 64 bits for HTTP/3, whose ids are QUIC's */
    const char       *method;   size_t method_len;
    const char       *path;     size_t path_len;   /* with the query, as sent */
    march_h2_field_t *fields;   size_t nfields;
    const uint8_t    *body;     size_t body_len;
    int               head;     /* method is HEAD: the response carries no body */
    march_h2_head_t  *shared;   /* owns method and fields */
    uint8_t          *body_mem; /* the body (NULL when empty) */
    size_t            path_cap; /* room for the path, after this struct */
} march_h2_request_t;

void march_h2_request_free(march_h2_request_t *r);

/* The calling thread serves no more HTTP/2: free the blocks it keeps for
 * reuse.  Safe to call at any time, on any thread. */
void march_h2_thread_done(void);

/* A new connection on [cfg] (copied).  Our SETTINGS, and the WINDOW_UPDATE
 * that raises the connection window, are already queued for sending. */
march_h2_conn_t *march_h2_conn_new(const march_h2_config_t *cfg);
void             march_h2_conn_free(march_h2_conn_t *c);

/* Feed plaintext received from the peer, starting with the client preface.
 * Everything is consumed (a partial frame is kept inside).  Returns 0, or -1
 * once the connection has failed: a GOAWAY is queued, nothing more will be
 * read, and the caller sends the output and closes. */
int march_h2_conn_feed(march_h2_conn_t *c, const uint8_t *buf, size_t len);

/* The next complete request, or NULL.  The caller owns it, and answers its
 * stream with march_h2_conn_respond (or march_h2_conn_reset). */
march_h2_request_t *march_h2_conn_next_request(march_h2_conn_t *c);

/* Answer [stream_id].  Header names are lowercased, connection-specific
 * fields dropped and content-length set from [body_len]; a field whose name
 * or value holds CR, LF or NUL turns the response into a 500.  [head_only]
 * sends the headers alone.  The body is copied.  A stream the peer has
 * reset (or that the connection no longer has) is skipped: returns 0
 * either way, -1 only when out of memory. */
int march_h2_conn_respond(march_h2_conn_t *c, uint32_t stream_id, int status,
                          const march_h2_field_t *fields, size_t nfields,
                          const uint8_t *body, size_t body_len, int head_only);

/* Reset [stream_id] with [code] (a handler that failed after its headers
 * were queued, say). */
void march_h2_conn_reset(march_h2_conn_t *c, uint32_t stream_id, uint32_t code);

/* Stop taking new streams: queue GOAWAY with the last stream id accepted.
 * Streams already open finish. */
void march_h2_conn_shutdown(march_h2_conn_t *c, uint32_t code);

/* Bytes waiting to be sent, and how many of them were sent. */
const uint8_t *march_h2_conn_output(const march_h2_conn_t *c, size_t *len);
void           march_h2_conn_consume_output(march_h2_conn_t *c, size_t n);

/* The connection is finished: failed, or shut down (by either side) with no
 * stream left.  Send the output, then close. */
int march_h2_conn_done(const march_h2_conn_t *c);
/* Streams open, from the peer's HEADERS to our END_STREAM (or a reset). */
uint32_t march_h2_conn_open_streams(const march_h2_conn_t *c);
/* The preface and the peer's first SETTINGS have arrived. */
int march_h2_conn_started(const march_h2_conn_t *c);

/* Output waiting to be sent: what march_h2_conn_output holds, plus response
 * DATA waiting on a flow-control window.  Full: that and [extra] (bytes the
 * caller still holds, such as TLS records) reach cfg.max_output; the caller
 * starts no handler until it drains. */
size_t march_h2_conn_queued(const march_h2_conn_t *c);
int    march_h2_conn_output_full(const march_h2_conn_t *c, size_t extra);

/* When the next timeout falls due (the clock's milliseconds), or 0 for
 * none.  Call after every feed, respond or consume: it also notices output
 * that has just started waiting. */
int64_t march_h2_conn_deadline(march_h2_conn_t *c);
/* Apply the timeouts that are due.  A stalled request body resets its
 * stream (CANCEL); a stalled preface or header block, or an idle
 * connection, queues a GOAWAY and finishes the connection.  Returns 1 when
 * queued output has stopped moving: close now, nothing more can be sent. */
int march_h2_conn_tick(march_h2_conn_t *c);

#endif
