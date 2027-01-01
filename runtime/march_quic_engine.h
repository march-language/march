/* runtime/march_quic_engine.h — a QUIC endpoint (RFC 9000), client or server.
 *
 * The protocol engine between UDP datagrams and streams, on ngtcp2 and
 * OpenSSL.  It does no I/O, reads no clock and touches no March heap: the host
 * feeds it datagrams and the time, sends the datagrams it hands back, calls
 * mq_tick when a deadline passes, and collects events.
 *
 * Locking, for a host with threads:
 * - mq_conn_* and mq_stream_* need only their connection's lock.
 * - mq_feed, mq_tick, mq_accept, mq_connect, mq_conn_free and mq_endpoint_*
 *   belong to one driver thread, which calls them with no lock held.
 * - The driver holds a connection's lock while it works on it (cfg.conn_lock),
 *   from mq_accept or mq_connect until mq_conn_free.  Before mq_accept only the
 *   driver knows the connection, and the hook is not called.  After
 *   mq_conn_free no other thread may use it.
 * - cfg.lock guards the ID table, the deadlines and the counters.  It is taken
 *   last and never held across a call out.
 * - A call on a connection can bring mq_endpoint_deadline forward: wake a
 *   driver that sleeps until the old one.
 *
 * Times are nanoseconds on any clock that never goes back.  Threads may read it
 * before they wait for a lock: a time that is behind is brought up.
 * Design: specs/plans/2026-12-22-quic-layer-plan.md. */
#ifndef MARCH_QUIC_ENGINE_H
#define MARCH_QUIC_ENGINE_H

#include <openssl/ssl.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/socket.h>

#define MQ_MS 1000000ull
#define MQ_NEVER UINT64_MAX
#define MQ_MAX_DATAGRAM 1452 /* the most mq_conn_send and mq_endpoint_send write */

typedef struct mq_endpoint mq_endpoint_t;
typedef struct mq_conn mq_conn_t;

typedef struct {
    struct sockaddr_storage local, remote;
    socklen_t local_len, remote_len;
} mq_path_t;

typedef struct {
    /* TLS for accepted connections, with its ALPN callback and
     * mq_client_hello set; NULL: a client-only endpoint.  The endpoint takes
     * its own reference. */
    SSL_CTX *server_ctx;
    uint8_t  secret[32];          /* for Retry and stateless reset tokens; random, per process */
    uint32_t max_conns, max_half_open, retry_half_open;
    uint32_t max_streams_bidi, max_streams_uni;   /* that the peer may have open */
    uint64_t stream_window, conn_window;          /* unread bytes we let the peer send */
    size_t   max_send_buffer;                     /* unacknowledged bytes, a stream */
    /* Not 0: more than that, up to this, on a link that carries it.  A
     * connection then holds up to twice its congestion window, which grows only
     * as the peer acknowledges; each of its streams may hold max_send_buffer
     * anyway.  A fixed buffer is all that is sent in a round trip: 256 KiB is
     * 100 Mbit/s at 20 ms. */
    size_t   max_send_growth;
    /* Send buffers and unread data, all connections.  Writers on several threads
     * at once can each pass it by one write. */
    size_t   max_buffered;
    uint32_t max_resets, max_paths;               /* per flood_window */
    uint64_t flood_window;
    uint32_t max_early;                           /* early ClientHello halves held */
    uint64_t early_hold;
    uint64_t handshake_timeout, idle_timeout, retry_timeout;
    /* More than one endpoint on one address, each with its own socket (the
     * kernel picks one by the client's address): this one is [shard] of
     * [shards], and the IDs it issues say so, to those who have [id_key].  When
     * a client changes its address, its packets may arrive at another endpoint;
     * that one gives them to [elsewhere], for the host to feed to [owner].  All
     * of them share [secret] and [id_key].  [shards] is at most 256; 0 or 1:
     * alone.  mq_feed calls [elsewhere], with no lock held. */
    unsigned shard, shards;
    uint8_t  id_key[16];
    void (*elsewhere)(void *ud, unsigned owner, const mq_path_t *path, uint8_t ecn, const uint8_t *p, size_t n);
    /* Optional; see "Locking" above. */
    void (*lock)(void *ud);
    void (*unlock)(void *ud);
    void (*conn_lock)(void *ud, mq_conn_t *c);
    void (*conn_unlock)(void *ud, mq_conn_t *c);
    void *ud;
} mq_config_t;

/* The defaults, and a random secret and id_key.  -1 if there is no randomness. */
int mq_config_default(mq_config_t *cfg);

mq_endpoint_t *mq_endpoint_new(const mq_config_t *cfg);   /* NULL: out of memory */
/* Frees its connections too, without telling their peers. */
void mq_endpoint_free(mq_endpoint_t *ep);

/* One datagram received on [path].  Returns the connection it belonged to, to
 * collect events and output from, or NULL.  Until mq_accept has given it to the
 * host, the next mq_feed or mq_tick may free it. */
mq_conn_t *mq_feed(mq_endpoint_t *ep, const mq_path_t *path, uint8_t ecn,
                   const uint8_t *p, size_t n, uint64_t now);
/* Answers that belong to no connection (Retry, version negotiation, stateless
 * reset, refusals).  Bytes written to [buf] (MQ_MAX_DATAGRAM), 0 when none. */
size_t mq_endpoint_send(mq_endpoint_t *ep, mq_path_t *path, uint8_t *buf);

/* The earliest deadline of the endpoint and its connections, or MQ_NEVER. */
uint64_t mq_endpoint_deadline(mq_endpoint_t *ep);
/* Whether a writer waits for the endpoint to have room (max_buffered).  Only
 * mq_tick notices room, so the driver must run it soon.  Any thread. */
int mq_endpoint_blocked(mq_endpoint_t *ep);
/* Run what is due.  Call repeatedly: each call returns one connection with
 * something to collect, and NULL when nothing is due. */
mq_conn_t *mq_tick(mq_endpoint_t *ep, uint64_t now);

/* TLS for the connections accepted from here on, as cfg.server_ctx was: a
 * renewed certificate, or the first one, until which an endpoint made without
 * any answers no client.  The driver's thread. */
void mq_endpoint_set_server_ctx(mq_endpoint_t *ep, SSL_CTX *ctx);
/* For SSL_CTX_set_client_hello_cb on a server's context: a client that sends no
 * QUIC transport parameters gets the alert RFC 9001, 8.2 names, which ngtcp2
 * alone does not send. */
int mq_client_hello(SSL *ssl, int *alert, void *arg);

/* From here on, new connections are refused.  Those that exist go on. */
void mq_endpoint_refuse(mq_endpoint_t *ep);

/* A connection whose handshake a client has completed, or NULL.  The host owns
 * it from here, and frees it. */
mq_conn_t *mq_accept(mq_endpoint_t *ep);
/* A new client connection.  [ssl] has its trust, server name and ALPN set; the
 * connection owns it, also on failure (NULL). */
mq_conn_t *mq_connect(mq_endpoint_t *ep, SSL *ssl, const mq_path_t *path, uint64_t now);

typedef struct {
    uint32_t conns, half_open;
    size_t   ids;                 /* connection IDs that lead to a connection */
    uint32_t early;               /* early ClientHello halves held */
    size_t   buffered;
    uint64_t ids_issued;
    uint64_t retries, dropped, stateless_resets, elsewhere;
} mq_endpoint_stats_t;
void mq_endpoint_stats(mq_endpoint_t *ep, mq_endpoint_stats_t *out);

/* ── Connections ─────────────────────────────────────────────────────── */

typedef enum {
    MQ_EV_NONE,
    MQ_EV_CONNECTED,   /* the handshake is complete */
    MQ_EV_OPENED,      /* the peer opened [stream] */
    MQ_EV_READABLE,    /* mq_stream_read has something new: data, the end or a reset */
    MQ_EV_WRITABLE,    /* after a write that took less than it was given */
    MQ_EV_STOPPED,     /* the peer will read no more of [stream]; [code] */
    MQ_EV_STREAMS,     /* mq_stream_open may work again */
    MQ_EV_CLOSED       /* the connection is over: mq_conn_closed says why.  Always the last. */
} mq_event_kind;
typedef struct {
    mq_event_kind kind;
    int64_t       stream;
    uint64_t      code;
    void         *user;           /* mq_stream_set_user's, or NULL */
} mq_event_t;
/* The next event; 0 when there is none. */
int mq_conn_event(mq_conn_t *c, mq_event_t *ev);

/* The next datagram to send, or 0.  Call until 0 after anything that may have
 * made output: feed, tick, a write, a read (it grants credit), a close. */
size_t mq_conn_send(mq_conn_t *c, mq_path_t *path, uint8_t *ecn, uint8_t *buf, uint64_t now);
uint64_t mq_conn_deadline(mq_conn_t *c);

typedef enum {
    MQ_OPEN,
    MQ_CLOSED_LOCAL,      /* mq_conn_close */
    MQ_CLOSED_PEER,       /* the peer's application closed it: code, reason */
    MQ_CLOSED_TRANSPORT,  /* either side saw a protocol or TLS error: code, reason */
    MQ_CLOSED_IDLE,
    MQ_CLOSED_HANDSHAKE,  /* the handshake took too long */
    MQ_CLOSED_RESET       /* the peer has forgotten this connection */
} mq_close_kind;
/* [reason] is NUL-terminated, cut to fit, and may hold any bytes the peer sent. */
mq_close_kind mq_conn_closed(const mq_conn_t *c, uint64_t *code, const char **reason);
/* Close with an application code.  Streams end at once; unsent data is lost.
 * When the connection ends any other way, a stream that the peer had finished
 * can still be read to its end, or stopped, until mq_conn_free. */
void mq_conn_close(mq_conn_t *c, uint64_t code, const char *reason, size_t reason_len, uint64_t now);
/* The host is done with [c].  It stays inside the
 * endpoint, unseen, while late packets must still be answered. */
void mq_conn_free(mq_conn_t *c, uint64_t now);

/* While [every] nanoseconds pass without a packet, send one that the peer must
 * acknowledge, so that a peer that waits for a slow answer does not let the
 * connection go idle.  A peer that is gone still ends it.  MQ_NEVER: stop. */
void        mq_conn_keep_alive(mq_conn_t *c, uint64_t every);
void        mq_conn_set_user(mq_conn_t *c, void *user);
void       *mq_conn_user(const mq_conn_t *c);
void        mq_conn_path(const mq_conn_t *c, mq_path_t *out);
SSL        *mq_conn_ssl(const mq_conn_t *c);     /* for ALPN and the peer's certificate */
int         mq_conn_established(const mq_conn_t *c);

typedef struct {
    uint64_t rtt;                 /* smoothed; nanoseconds */
    uint64_t cwnd, bytes_sent, bytes_recv, pkts_sent, pkts_recv, pkts_lost;
} mq_conn_stats_t;
void        mq_conn_stats(const mq_conn_t *c, mq_conn_stats_t *out);
/* Streams that are not over: one lasts until the host has ended both its sides
 * and the peer has all of it.  After MQ_EV_CLOSED: those still to be read. */
size_t      mq_conn_streams(const mq_conn_t *c);

/* ── Streams ─────────────────────────────────────────────────────────── */

typedef enum {
    MQ_OK = 0,
    MQ_AGAIN = -1,     /* nothing to read yet; the peer's stream limit is reached */
    MQ_FIN = -2,       /* the peer finished, and every byte has been read */
    MQ_RESET = -3,     /* the peer reset the stream (reading): *code */
    MQ_STOPPED = -4,   /* the peer stopped the stream (writing): *code */
    MQ_CLOSED = -5,    /* no such stream, or the connection is over */
    MQ_NOMEM = -6
} mq_rc;

mq_rc mq_stream_open(mq_conn_t *c, int uni, int64_t *stream);
/* What its events carry.  0: no such stream (any more). */
int mq_stream_set_user(mq_conn_t *c, int64_t stream, void *user);
/* Queue data (copied).  *taken may be less than n, or 0: the buffer is full,
 * and MQ_EV_WRITABLE follows. */
mq_rc mq_stream_write(mq_conn_t *c, int64_t stream, const uint8_t *p, size_t n,
                      size_t *taken, uint64_t *code);
mq_rc mq_stream_finish(mq_conn_t *c, int64_t stream);
mq_rc mq_stream_reset(mq_conn_t *c, int64_t stream, uint64_t code);
/* MQ_OK with *got > 0, or why not.  Reading is what lets the peer send more. */
mq_rc mq_stream_read(mq_conn_t *c, int64_t stream, uint8_t *buf, size_t cap,
                     size_t *got, uint64_t *code);
mq_rc mq_stream_stop(mq_conn_t *c, int64_t stream, uint64_t code);

#endif
