/* runtime/march_https.c — the HTTPS server's process-wide configuration,
 * the builtins that need no OpenSSL, and the fd -> TLS session registry.
 * Linked into every program; everything that needs OpenSSL is in
 * march_https_tls.c / march_tls_server.c / march_tls_session.c, which a
 * program links only when it reaches TLS (see march_tls_ops.h). */

#include "march_https.h"
#include "march_tls_ops.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

march_https_config_t g_march_https = {
    .tls = 0, .handshake_secs = 10, .header_secs = 30, .progress_secs = 30,
    .idle_secs = 60, .poll_secs = 60, .wait_for_cert = 0, .files = 0,
    .main_protos = 0, .nlisteners = 0,
    .max_request = MARCH_HTTP_MAX_REQUEST_DEFAULT,
};

const march_tls_ops_t *g_march_tls_ops = NULL;

void march_http_server_set_timeouts(int64_t handshake_secs, int64_t header_secs,
                                    int64_t progress_secs) {
    if (handshake_secs > 0) g_march_https.handshake_secs = (int)handshake_secs;
    if (header_secs > 0)    g_march_https.header_secs = (int)header_secs;
    if (progress_secs > 0)  g_march_https.progress_secs = (int)progress_secs;
}

void march_http_server_set_max_request(int64_t n) {
    if (n > 0) g_march_https.max_request = n;
}

void march_http_server_set_main_protocols(int64_t protos) {
    g_march_https.main_protos = (uint32_t)protos;
}

static int64_t g_max_request_env;   /* 0: unset or invalid */
static pthread_once_t g_max_request_once = PTHREAD_ONCE_INIT;

static void max_request_env_init(void) {
    const char *v = getenv("MARCH_HTTP_MAX_REQUEST_BYTES");
    if (!v || !*v) return;
    char *end = NULL;
    long long n = strtoll(v, &end, 10);
    if (end && *end == '\0' && n > 0) {
        g_max_request_env = (int64_t)n;
    } else {
        fprintf(stderr, "march: http: ignoring MARCH_HTTP_MAX_REQUEST_BYTES=%s "
                        "(want a positive integer)\n", v);
    }
}

size_t march_http_max_request(void) {
    pthread_once(&g_max_request_once, max_request_env_init);
    int64_t n = g_max_request_env > 0 ? g_max_request_env : g_march_https.max_request;
    if (n <= 0) n = MARCH_HTTP_MAX_REQUEST_DEFAULT;
    return (size_t)n;
}

void march_http_server_add_listener(int64_t port, int64_t tls, int64_t protos,
                                    void *pipeline) {
    /* The closure is owned (Borrow.extern_owned_builtins): it lives for the
     * whole server run, like listen's pipeline.  The stdlib checks the count,
     * the ports and the protocols before adding any; past the cap this is a
     * bug, not a configuration error. */
    if (g_march_https.nlisteners >= MARCH_HTTP_MAX_LISTENERS) {
        fprintf(stderr, "march: http: more than %d listeners\n", MARCH_HTTP_MAX_LISTENERS);
        abort();
    }
    march_http_listener_t *l = &g_march_https.listeners[g_march_https.nlisteners++];
    l->port = (int)port;
    l->tls = tls != 0;
    l->protos = (uint32_t)protos;
    l->pipeline = pipeline;
}

void march_http_server_plain_listener(int64_t port, void *pipeline) {
    march_http_server_add_listener(port, 0, 0, pipeline);
}

int march_https_tls_listeners(void) {
    int n = 0;
    for (int i = 0; i < g_march_https.nlisteners; i++) n += g_march_https.listeners[i].tls;
    return n;
}

void march_https_on_listen(void) {
    static int started;
    if (started || !g_march_https.tls) return;
    started = 1;
    if (g_march_https.files && g_march_https.poll_secs > 0 && g_march_tls_ops &&
        g_march_tls_ops->poller_start(g_march_https.poll_secs) != 0)
        fprintf(stderr, "march: https: cannot start the certificate poller\n");
    if (march_https_awaiting_cert())
        fprintf(stderr, "march: https: no certificate yet; the HTTPS port opens "
                        "when one is installed\n");
}

int march_https_awaiting_cert(void) {
    return g_march_https.tls && g_march_tls_ops && g_march_tls_ops->slot_generation() == 0;
}

int64_t march_http_conn_is_tls(int64_t fd) {
    if (fd < 0 || fd > 0x7fffffff) return 0;
    return mts_registry_get((int)fd) != NULL;
}

/* The descriptors that speak HTTP/2, one byte each: a handler's Conn knows
 * its connection only by fd, and may ask from any thread. */
static pthread_mutex_t g_h2_mu = PTHREAD_MUTEX_INITIALIZER;
static unsigned char *g_h2_fds;
static size_t g_h2_cap;

void march_http_conn_set_h2(int fd, int on) {
    if (fd < 0) return;
    pthread_mutex_lock(&g_h2_mu);
    if ((size_t)fd >= g_h2_cap && on) {
        size_t cap = g_h2_cap ? g_h2_cap : 1024;
        while (cap <= (size_t)fd) cap *= 2;
        unsigned char *n = realloc(g_h2_fds, cap);
        if (!n) { pthread_mutex_unlock(&g_h2_mu); return; }
        memset(n + g_h2_cap, 0, cap - g_h2_cap);
        g_h2_fds = n;
        g_h2_cap = cap;
    }
    if ((size_t)fd < g_h2_cap) g_h2_fds[fd] = on != 0;
    pthread_mutex_unlock(&g_h2_mu);
}

int64_t march_http_conn_is_h2(int64_t fd) {
    int r = 0;
    pthread_mutex_lock(&g_h2_mu);
    if (fd >= 0 && (uint64_t)fd < g_h2_cap) r = g_h2_fds[fd];
    pthread_mutex_unlock(&g_h2_mu);
    return r;
}

/* ── the fd -> session registry ───────────────────────────────────────── */
/* WebSocket functions, HttpServer.scheme and both servers' close paths find
 * a connection's TLS session by its fd. Entries hold pointers only. */

static pthread_mutex_t g_reg_mu = PTHREAD_MUTEX_INITIALIZER;
static march_tls_session_t **g_reg;
static size_t g_reg_cap;

void mts_registry_put(int fd, march_tls_session_t *s) {
    if (fd < 0) return;
    pthread_mutex_lock(&g_reg_mu);
    if ((size_t)fd >= g_reg_cap) {
        size_t cap = g_reg_cap ? g_reg_cap : 1024;
        while (cap <= (size_t)fd) cap *= 2;
        march_tls_session_t **n = realloc(g_reg, cap * sizeof *n);
        if (!n) { pthread_mutex_unlock(&g_reg_mu); return; }
        memset(n + g_reg_cap, 0, (cap - g_reg_cap) * sizeof *n);
        g_reg = n;
        g_reg_cap = cap;
    }
    g_reg[fd] = s;
    pthread_mutex_unlock(&g_reg_mu);
}

march_tls_session_t *mts_registry_get(int fd) {
    march_tls_session_t *s = NULL;
    pthread_mutex_lock(&g_reg_mu);
    if (fd >= 0 && (size_t)fd < g_reg_cap) s = g_reg[fd];
    pthread_mutex_unlock(&g_reg_mu);
    return s;
}

march_tls_session_t *mts_registry_acquire(int fd, uint32_t gen) {
    march_tls_session_t *s = NULL;
    pthread_mutex_lock(&g_reg_mu);
    if (fd >= 0 && (size_t)fd < g_reg_cap) s = g_reg[fd];
    /* Only sessions exist in the registry once the ops table is installed. */
    if (s && gen != 0 && g_march_tls_ops->gen(s) != gen) s = NULL;
    if (s) g_march_tls_ops->retain(s);
    pthread_mutex_unlock(&g_reg_mu);
    return s;
}

march_tls_session_t *mts_registry_take(int fd) {
    march_tls_session_t *s = NULL;
    pthread_mutex_lock(&g_reg_mu);
    if (fd >= 0 && (size_t)fd < g_reg_cap) { s = g_reg[fd]; g_reg[fd] = NULL; }
    pthread_mutex_unlock(&g_reg_mu);
    return s;
}
