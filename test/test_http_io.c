/* test/test_http_io.c — conn_state_t lifecycle and buffers (march_http_io.c).
 *
 * What a connection holds, and when:
 *   - a fresh conn_state_t has no read buffer and no write block;
 *   - recv allocates the read buffer, grows it for a large request, and
 *     conn_state_read_drained frees it once nothing is left in it;
 *   - the write block (wbuf + scratch_snap) appears only on request;
 *   - the free list reuses objects LIFO but holds at most
 *     CONN_FREE_LIST_MAX of them.
 * Plus a partial-write round trip through march_send_nonblocking. */

#include "march_http_io.h"
#include "march_tls_ops.h"

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/* Link stubs: plaintext connections never reach the TLS ops, and the
 * request cap normally comes from march_https.c. */
const march_tls_ops_t *g_march_tls_ops = NULL;
size_t march_http_max_request(void) { return 1u << 20; }

static int failures = 0;
#define CHECK(cond) do { if (!(cond)) { \
    fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
    failures++; } } while (0)

static void make_pair(int fds[2]) {
    int rc = socketpair(AF_UNIX, SOCK_STREAM, 0, fds);
    assert(rc == 0);
    /* Room for more than two initial read buffers in flight (the default
     * AF_UNIX buffers are smaller on some systems). */
    int sz = 256 * 1024;
    for (int i = 0; i < 2; i++) {
        setsockopt(fds[i], SOL_SOCKET, SO_SNDBUF, &sz, sizeof sz);
        setsockopt(fds[i], SOL_SOCKET, SO_RCVBUF, &sz, sizeof sz);
    }
    march_set_nonblocking(fds[0]);
    march_set_nonblocking(fds[1]);
}

static void test_fresh_state_holds_no_buffers(void) {
    conn_state_t *c = conn_state_alloc();
    CHECK(c != NULL);
    CHECK(c->rbuf == NULL && c->rbuf_cap == 0 && c->rbuf_len == 0);
    CHECK(c->wbuf == NULL && c->scratch_snap == NULL);
    CHECK(sizeof(conn_state_t) < 2048);   /* the 24 KB write state is out of line */
    conn_state_free(c);
}

static void test_read_buffer_lifecycle(void) {
    int fds[2];
    make_pair(fds);
    conn_state_t *c = conn_state_alloc();
    c->fd = fds[0];

    /* Nothing to read: no buffer is kept. */
    CHECK(march_recv_nonblocking(c) == IO_PARTIAL);
    CHECK(c->rbuf == NULL);

    const char req[] = "GET / HTTP/1.1\r\nHost: x\r\n\r\n";
    CHECK(write(fds[1], req, sizeof req - 1) == (ssize_t)(sizeof req - 1));
    CHECK(march_recv_nonblocking(c) == IO_COMPLETE);
    CHECK(c->rbuf != NULL && c->rbuf_cap == CONN_READ_BUF_SIZE);
    CHECK(c->rbuf_len == sizeof req - 1);
    CHECK(c->read_more == 0);              /* a short read emptied the socket */

    /* Still holding bytes: drained is a no-op. */
    conn_state_read_drained(c);
    CHECK(c->rbuf != NULL);

    /* Consumed (as handle_read does): drained frees it. */
    c->rbuf_len = 0;
    conn_state_read_drained(c);
    CHECK(c->rbuf == NULL && c->rbuf_cap == 0);

    /* Pipelined requests overflowing the buffer: the read stops at a full
     * buffer with complete requests in it and says the socket may hold
     * more (edge-triggered: no new event would). */
    {
        size_t want = 2 * CONN_READ_BUF_SIZE, sent = 0;
        char *pipe_buf = malloc(want);
        for (size_t i = 0; i + (sizeof req - 1) <= want; i += sizeof req - 1)
            memcpy(pipe_buf + i, req, sizeof req - 1);
        ssize_t n = write(fds[1], pipe_buf, want);
        if (n > 0) sent = (size_t)n;
        CHECK(sent > CONN_READ_BUF_SIZE);
        CHECK(march_recv_nonblocking(c) == IO_COMPLETE);
        CHECK(c->rbuf_len == CONN_READ_BUF_SIZE);
        CHECK(c->read_more == 1);
        /* Drain the rest so the next case starts clean. */
        char sink[65536];
        while (read(fds[0], sink, sizeof sink) > 0) {}
        c->rbuf_len = 0;
        conn_state_read_drained(c);
        free(pipe_buf);
    }

    /* A body larger than the initial buffer grows it, and the request
     * completes once all of it is in. */
    size_t body = 3 * CONN_READ_BUF_SIZE;
    char hdr[128];
    int hl = snprintf(hdr, sizeof hdr,
                      "POST /u HTTP/1.1\r\nHost: x\r\nContent-Length: %zu\r\n\r\n", body);
    char *msg = malloc((size_t)hl + body);
    memcpy(msg, hdr, (size_t)hl);
    memset(msg + hl, 'a', body);
    size_t off = 0, total = (size_t)hl + body;
    io_result_t r = IO_PARTIAL;
    while (off < total) {
        ssize_t n = write(fds[1], msg + off, total - off);
        if (n > 0) off += (size_t)n;
        r = march_recv_nonblocking(c);
        CHECK(r != IO_ERROR && r != IO_TOO_LARGE);
    }
    while (r != IO_COMPLETE && r != IO_ERROR) r = march_recv_nonblocking(c);
    CHECK(r == IO_COMPLETE);
    CHECK(c->rbuf_cap > CONN_READ_BUF_SIZE);
    CHECK(c->rbuf_len == total);
    c->rbuf_len = 0;
    conn_state_read_drained(c);
    CHECK(c->rbuf == NULL);
    free(msg);

    close(fds[0]);
    close(fds[1]);
    conn_state_free(c);
}

static void test_write_block(void) {
    conn_state_t *c = conn_state_alloc();
    CHECK(conn_state_reserve_write(c) == 0);
    CHECK(c->wbuf != NULL && c->scratch_snap != NULL);
    struct iovec *w = c->wbuf;
    CHECK(conn_state_reserve_write(c) == 0);      /* idempotent */
    CHECK(c->wbuf == w);
    /* Every iovec slot and every scratch byte is usable. */
    memset(c->wbuf, 0, CONN_BATCH_IOV_MAX * sizeof(struct iovec));
    memset(c->scratch_snap, 0x5a, MARCH_RESPONSE_SCRATCH_SIZE);

    /* A partial write round trip: more than the socket buffer holds. */
    int fds[2];
    make_pair(fds);
    c->fd = fds[0];
    size_t chunk = 256 * 1024;
    char *big = malloc(chunk);
    memset(big, 'b', chunk);
    c->wbuf[0].iov_base = (void *)"HTTP/1.1 200 OK\r\n\r\n";
    c->wbuf[0].iov_len  = 19;
    c->wbuf[1].iov_base = big;
    c->wbuf[1].iov_len  = chunk;
    c->wbuf[2].iov_base = c->scratch_snap;
    c->wbuf[2].iov_len  = 100;
    c->wbuf_count = 3;
    c->wbuf_pos   = 0;
    size_t want = 19 + chunk + 100, got = 0;
    char sink[65536];
    io_result_t r;
    while ((r = march_send_nonblocking(c)) == IO_PARTIAL) {
        ssize_t n;
        while ((n = read(fds[1], sink, sizeof sink)) > 0) got += (size_t)n;
    }
    CHECK(r == IO_COMPLETE);
    ssize_t n;
    while ((n = read(fds[1], sink, sizeof sink)) > 0) got += (size_t)n;
    CHECK(got == want);
    free(big);
    close(fds[0]);
    close(fds[1]);
    conn_state_free(c);
}

static void test_free_list_cap(void) {
    enum { N = CONN_FREE_LIST_MAX * 4 };
    conn_state_t *cs[N];
    /* Drain whatever earlier tests left pooled, so the list starts empty. */
    for (int i = 0; i < N; i++) cs[i] = conn_state_alloc();
    for (int i = 0; i < N; i++) conn_state_free(cs[i]);
    /* Only the first CONN_FREE_LIST_MAX freed were pooled (the rest went
     * back to malloc), and reuse is LIFO: the top of the list is the last
     * one pooled, not the last one freed. Pooled objects keep no buffers. */
    conn_state_t *a = conn_state_alloc();
    CHECK(a == cs[CONN_FREE_LIST_MAX - 1]);
    CHECK(conn_state_reserve_write(a) == 0);
    a->fd = 42;
    conn_state_free(a);
    conn_state_t *b = conn_state_alloc();
    CHECK(b == a && b->fd == 0);
    CHECK(b->rbuf == NULL && b->wbuf == NULL && b->scratch_snap == NULL);
    CHECK(b->pending_release == NULL && b->pending_release_n == 0);
    conn_state_free(b);
}

/* A drained deferred write gives its block back: an idle keep-alive
 * connection that was once slow to read holds no write state. */
static void test_write_block_freed_on_drain(void) {
    conn_state_t *c = conn_state_alloc();
    CHECK(conn_state_reserve_write(c) == 0);
    c->wbuf_count = 3;
    c->wbuf_pos   = 1;
    conn_state_write_drained(c);
    CHECK(c->wbuf == NULL && c->scratch_snap == NULL);
    CHECK(c->wbuf_count == 0 && c->wbuf_pos == 0);
    conn_state_write_drained(c);          /* idempotent */
    CHECK(conn_state_reserve_write(c) == 0 && c->wbuf != NULL);
    conn_state_free(c);
}

/* Parked results live in the write block, at most EVLOOP_PIPELINE_BATCH. */
static void test_park_pending_lazy(void) {
    conn_state_t *c = conn_state_alloc();
    CHECK(c->pending_release == NULL);
    static int dummy[EVLOOP_PIPELINE_BATCH + 1];
    CHECK(conn_state_park_pending(c, &dummy[0]) == -1);   /* no write block */
    CHECK(conn_state_reserve_write(c) == 0);
    for (int i = 0; i < EVLOOP_PIPELINE_BATCH; i++)
        CHECK(conn_state_park_pending(c, &dummy[i]) == 0);
    CHECK(c->pending_release != NULL && c->pending_release_n == EVLOOP_PIPELINE_BATCH);
    CHECK(c->pending_release[3] == &dummy[3]);
    CHECK(conn_state_park_pending(c, &dummy[EVLOOP_PIPELINE_BATCH]) == -1);
    c->pending_release_n = 0;             /* as if released */
    conn_state_write_drained(c);
    CHECK(c->pending_release == NULL && c->wbuf == NULL);
    conn_state_free(c);
}

/* Memory relief is rate-limited and safe to call at any time. */
static void test_release_memory(void) {
    march_http_maybe_release_memory();    /* below the threshold: nothing */
    march_http_note_freed(8u << 20);
    march_http_maybe_release_memory();    /* runs malloc's relief */
    march_http_note_freed(8u << 20);
    march_http_maybe_release_memory();    /* within the second: skipped */
    char *p = malloc(1 << 20);            /* malloc still works afterwards */
    CHECK(p != NULL);
    memset(p, 1, 1 << 20);
    free(p);
}

int main(void) {
    test_fresh_state_holds_no_buffers();
    test_read_buffer_lifecycle();
    test_write_block();
    test_free_list_cap();
    test_write_block_freed_on_drain();
    test_park_pending_lazy();
    test_release_memory();
    if (failures) {
        fprintf(stderr, "test_http_io: %d failure(s)\n", failures);
        return 1;
    }
    printf("test_http_io: all passed\n");
    return 0;
}
