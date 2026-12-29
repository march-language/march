/* The UDP side of QUIC (runtime/march_quic_sock.c) on loopback: datagrams that
 * cross the kernel in runs arrive as they were sent, whatever their sizes,
 * addresses and marks, and whatever the kernel refuses.
 * Run by scripts/quic-tls-test.sh --sock. */
#ifndef _GNU_SOURCE
#  define _GNU_SOURCE
#endif
#include <errno.h>
#include <sys/socket.h>
#if defined(__linux__)
static int test_sendmmsg(int fd, struct mmsghdr *mm, unsigned n, int flags);
#  define sendmmsg test_sendmmsg
#endif
#include "../runtime/march_quic_sock.c"
#undef sendmmsg

#include <arpa/inet.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>

int march_errno_now(void) { return errno; }   /* march_scheduler.c's */

#define MUST(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s (errno %d)\n", __FILE__, __LINE__, #x, errno); exit(1); } } while (0)

static uint64_t rng = 1;
static unsigned rnd(unsigned n) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return (unsigned)(rng % n); }

/* ── A kernel that refuses ────────────────────────────────────────────── */

static struct { int no_runs, runs_einval, few; size_t max_len; } want;
static struct { int calls, messages, datagrams, refused; } seen;

#if defined(__linux__)
/* As sendmmsg does: up to the first message that fails, and its error only when
 * it is the first. */
static int test_sendmmsg(int fd, struct mmsghdr *mm, unsigned n, int flags) {
    seen.calls++;
    if (want.few && seen.calls % 3 == 0) { errno = EAGAIN; return -1; }
    unsigned i = 0;
    for (; i < n && !(want.few && i == 2); i++) {
        struct msghdr *h = &mm[i].msg_hdr;
        int e = 0, run = 0;
        for (struct cmsghdr *k = CMSG_FIRSTHDR(h); k; k = CMSG_NXTHDR(h, k))
            run |= k->cmsg_level == SOL_UDP && k->cmsg_type == UDP_SEGMENT;
        MUST(run == (h->msg_iovlen > 1));
        if (run && want.no_runs) e = EIO;
        if (run && want.runs_einval) e = EINVAL;
        for (size_t j = 0; j < h->msg_iovlen; j++) if (want.max_len && h->msg_iov[j].iov_len > want.max_len) e = EMSGSIZE;
        if (!e && sendmsg(fd, h, flags) < 0) e = errno;
        if (e) { seen.refused++; if (i == 0) { errno = e; return -1; } break; }
        seen.messages++;
        seen.datagrams += (int)h->msg_iovlen;
    }
    return (int)i;
}
#endif

/* ── The test ─────────────────────────────────────────────────────────── */

#define PEERS 3
static march_quic_sock_t from, to[PEERS];
static march_quic_tx_t tx;
static march_quic_rx_t rx;

static void open_sock(march_quic_sock_t *s, int family, int any) {
    memset(s, 0, sizeof *s);
    MUST((s->fd = march_quic_socket(family)) >= 0);
    struct sockaddr_storage a;
    memset(&a, 0, sizeof a);
    a.ss_family = (sa_family_t)family;
    socklen_t len = family == AF_INET ? sizeof(struct sockaddr_in) : sizeof(struct sockaddr_in6);
    if (family == AF_INET) ((struct sockaddr_in *)&a)->sin_addr.s_addr = htonl(any ? INADDR_ANY : INADDR_LOOPBACK);
    else ((struct sockaddr_in6 *)&a)->sin6_addr = any ? in6addr_any : in6addr_loopback;
    MUST(bind(s->fd, (struct sockaddr *)&a, len) == 0);
    s->local_len = sizeof s->local;
    MUST(getsockname(s->fd, (struct sockaddr *)&s->local, &s->local_len) == 0);
    s->wildcard = march_quic_addr_is_any(&s->local);
}

/* What was sent, for each peer in order. */
typedef struct { size_t len; uint8_t ecn, first; } sent;
static sent log_[PEERS][4096];
static int nlog[PEERS], nread[PEERS];
static int marks_lost;
/* Linux delivers over loopback before the send returns; macOS a little later. */
static int arrives(int fd, int ms) {
    struct pollfd p = {.fd = fd, .events = POLLIN};
    return poll(&p, 1, ms) == 1;
}
static uint8_t serial;

static void add(int peer, size_t len, uint8_t ecn, int lost) {
    int i = tx.n++;
    tx.m[i].len = len;
    tx.m[i].ecn = ecn;
    memset(&tx.m[i].path, 0, sizeof tx.m[i].path);
    tx.m[i].path.remote = to[peer].local;
    tx.m[i].path.remote_len = to[peer].local_len;
    tx.m[i].path.local = from.local;
    tx.m[i].path.local_len = from.local_len;
    uint8_t first = serial++;
    for (size_t k = 0; k < len; k++) tx.buf[i][k] = (uint8_t)(first + k * 7);
    if (!lost) log_[peer][nlog[peer]++] = (sent){len, ecn, first};
}
static void send_all(void) {
    int full = 0;
    tx.from = 0;
    while (march_quic_sock_send(&from, &tx)) { MUST(++full < 1000); if (full > 50) poll(NULL, 0, 1); }
    MUST(tx.from == tx.n);
    tx.n = 0;
}
/* Everything that was sent has arrived: loopback loses nothing. */
static void read_all(void) {
    for (int i = 0; i < PEERS; i++) {
        const mq_path_t *path;
        const uint8_t *p;
        uint8_t ecn;
        while (nread[i] < nlog[i]) {
            MUST(arrives(to[i].fd, 5000));
            march_quic_sock_recv(&to[i], &rx);
            for (size_t n; march_quic_sock_next(&to[i], &rx, &path, &ecn, &p, &n);) {
                MUST(nread[i] < nlog[i]);
                sent w = log_[i][nread[i]++];
                MUST(n == w.len);
#if defined(__linux__)
                MUST(ecn == w.ecn);
#else
                if (ecn != w.ecn) { MUST(ecn == 0); marks_lost++; }   /* it may not let us mark */
#endif
                for (size_t k = 0; k < n; k++) MUST(p[k] == (uint8_t)(w.first + k * 7));
                MUST(same_addr(&path->remote, &from.local) && same_addr(&path->local, &to[i].local));
            }
        }
        MUST(!arrives(to[i].fd, 0));             /* and nothing else */
        nread[i] = nlog[i] = 0;
    }
}
static void begin(int family) {
    memset(&want, 0, sizeof want);
    memset(&seen, 0, sizeof seen);
    open_sock(&from, family, 0);
    for (int i = 0; i < PEERS; i++) open_sock(&to[i], family, 0);
}
static void end(const char *name) {
    read_all();
    close(from.fd);
    for (int i = 0; i < PEERS; i++) close(to[i].fd);
    printf("ok %s\n", name);
}
/* What a server sends: runs of full datagrams with short ones, other clients,
 * and other marks between them. */
static void mixed(size_t probe) {
    for (int round = 0; round < 60; round++) {
        for (int peer = 0, left = 0; tx.n < MARCH_QUIC_TX_BATCH; left--) {
            if (left <= 0) { peer = (int)rnd(PEERS); left = 1 + (int)rnd(30); }
            size_t len = rnd(6) ? 1200 : 1 + rnd(1300);
            if (probe && rnd(8) == 0) add(peer, probe, 0, 1);
            else add(peer, len, rnd(20) ? 2 : 0, 0);
        }
        send_all();
        read_all();
    }
}

int main(void) {
    begin(AF_INET);
    mixed(0);
    end("runs, short datagrams, other addresses and marks");
    int six = socket(AF_INET6, SOCK_DGRAM, 0);
    struct sockaddr_in6 lo = {.sin6_family = AF_INET6, .sin6_addr = in6addr_loopback};
    int have_six = six >= 0 && bind(six, (struct sockaddr *)&lo, sizeof lo) == 0;
    if (six >= 0) close(six);
    if (have_six) {
        begin(AF_INET6);
        mixed(0);
        end("... over IPv6");
    } else puts("SKIP ... over IPv6: this machine has none");
#if defined(__linux__)
    begin(AF_INET);
    for (int i = 0; i < MARCH_QUIC_TX_BATCH; i++) add(0, 1000, 2, 0);
    send_all();
    MUST(seen.messages == 1 && seen.datagrams == MARCH_QUIC_TX_BATCH);
    march_quic_sock_recv(&to[0], &rx);
    MUST(rx.n == 1 && rx.mm[0].msg_len == 1000 * MARCH_QUIC_TX_BATCH);   /* and arrives as one */
    nlog[0] = 0;
    for (int i = 0; i < MARCH_QUIC_TX_BATCH; i++) add(0, MQ_MAX_DATAGRAM, 2, 0);
    seen.messages = 0;
    send_all();
    MUST(seen.messages == (MQ_MAX_DATAGRAM * MARCH_QUIC_TX_BATCH + RUN_MAX - 1) / RUN_MAX);
    end("a batch to one address is one message, up to an IP packet's size");

    begin(AF_INET);
    want.max_len = 1300;
    mixed(1400);
    MUST(seen.refused > 0 && !atomic_load(&from.no_gso));
    end("a datagram too large for the path is lost alone");

    begin(AF_INET);
    want.no_runs = 1;
    mixed(0);
    MUST(seen.refused == 1 && atomic_load(&from.no_gso));
    end("a device that cannot cut runs is asked once");

    begin(AF_INET);
    want.runs_einval = 1;
    mixed(0);
    MUST(seen.refused > 0 && !atomic_load(&from.no_ecn));
    end("a refused run does not cost the marks");

    begin(AF_INET);
    want.few = 1;
    mixed(0);
    end("a socket that is full in the middle of a batch");
#endif
    /* Longer than any datagram of ours. */
    begin(AF_INET);
    static uint8_t junk[60000];
#if defined(__linux__)
    size_t n = sizeof junk;
#else
    size_t n = MARCH_QUIC_RX_SIZE + 1;
#endif
    MUST(sendto(from.fd, junk, n, 0, (struct sockaddr *)&to[0].local, to[0].local_len) == (ssize_t)n);
    MUST(arrives(to[0].fd, 5000));
    march_quic_sock_recv(&to[0], &rx);
    const mq_path_t *path; const uint8_t *p; uint8_t ecn;
    size_t got = 0;
    int one = march_quic_sock_next(&to[0], &rx, &path, &ecn, &p, &got);
    MUST(one ? got == n : n > MARCH_QUIC_RX_SIZE);
    MUST(!march_quic_sock_next(&to[0], &rx, &path, &ecn, &p, &got));
    end("one long datagram");
    if (marks_lost) printf("note: %d datagrams arrived without their congestion mark\n", marks_lost);
    return 0;
}
