/* runtime/march_http_mux.h — a connection that carries many requests at once.
 *
 * NOT part of the public API.  What the event loop needs from an HTTP/2 or
 * HTTP/3 connection to run its requests as jobs (march_http_evloop.c, "Jobs of
 * a multiplexed connection") without knowing which it is.  Loop thread only. */
#ifndef MARCH_HTTP_MUX_H
#define MARCH_HTTP_MUX_H

#include "march_h2_conn.h"     /* march_h2_request_t, march_h2_field_t */

#include <stddef.h>
#include <stdint.h>

typedef struct march_mux march_mux_t;

typedef struct {
    /* The next complete request, the caller's to free, or NULL. */
    march_h2_request_t *(*next_request)(march_mux_t *m);
    void (*respond)(march_mux_t *m, uint64_t stream_id, int status,
                    const march_h2_field_t *fields, size_t nfields,
                    const uint8_t *body, size_t body_len, int head_only);
    /* Give the stream up with an internal error. */
    void (*reset)(march_mux_t *m, uint64_t stream_id);
    /* Whether answers are no longer wanted: the connection only waits for its
     * jobs to end. */
    int  (*gone)(const march_mux_t *m);
    /* A job that had parked is over and answered.  May free the connection. */
    void (*job_back)(march_mux_t *m, int evfd);
} march_mux_ops_t;

struct march_mux {
    const march_mux_ops_t *ops;
    void *pipeline;              /* the listener's, borrowed */
    void *sock;                  /* the Socket in its Conns; set before the first job */
    int   say_h3;                /* answers carry Alt-Svc: HTTP/3 has the port too */
    int   jobs;                  /* parked on green threads: they hold its Conns */
};

/* Take [m]'s next requests as one job and run it; a job that parks gives its
 * unstarted requests to a new job, run the same way, until one finishes or
 * nothing is left.  0: nothing to run; 1: started.  (march_http_evloop.c) */
int march_mux_start_job(march_mux_t *m);

#endif
