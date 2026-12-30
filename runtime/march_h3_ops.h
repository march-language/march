/* runtime/march_h3_ops.h — how the always-linked event loop reaches HTTP/3.
 *
 * HTTP/3 needs ngtcp2, nghttp3 and OpenSSL 3.5, which only a program that calls
 * HttpServer.http3 links (march_h3_host.c).  That call installs this table, as
 * configuring TLS installs march_tls_ops.h's.
 *
 * Each host belongs to one event-loop thread, which calls all of it, except
 * [open].
 * Plan: specs/plans/2026-12-28-quic-slice6-http3.md. */
#ifndef MARCH_H3_OPS_H
#define MARCH_H3_OPS_H

#include <stdint.h>

typedef struct march_h3_host march_h3_host_t;

typedef struct {
    /* Up to [n] hosts in [out], which serve one [port] of march_http_bind_addr
     * together: each a UDP socket and the QUIC endpoint on it, whose requests go
     * to [pipeline] (borrowed).  How many, or 0 with errno.  [close] one that
     * gets no thread: the kernel sends it clients. */
    int      (*open)(int port, void *pipeline, int n, march_h3_host_t **out);
    /* To watch for reading: the socket, and what says that another host has
     * passed something on (-1: none). */
    void     (*fds)(const march_h3_host_t *h, int fd[2]);
    /* Receive, run what is due, start handlers, send.  1: there is more to do
     * now; the loop looks at its other work and calls again. */
    int      (*turn)(march_h3_host_t *h);
    /* When to call [turn] though nothing arrived (march_mono_ns), or UINT64_MAX. */
    uint64_t (*deadline)(const march_h3_host_t *h);
    /* Stop: refuse new connections and requests, and answer those there are. */
    void     (*stop)(march_h3_host_t *h);
    /* After [stop]: the clients have their answers. */
    int      (*idle)(const march_h3_host_t *h);
    /* Close whatever is left, and the socket.  No handler may be running. */
    void     (*close)(march_h3_host_t *h);
} march_h3_ops_t;

/* march_https.c, always linked.  NULL: this program has no HTTP/3. */
extern const march_h3_ops_t *g_march_h3_ops;

#endif
