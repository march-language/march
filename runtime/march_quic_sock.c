/* runtime/march_quic_sock.c — see march_quic_sock.h. */
#include "march_quic_sock.h"
#include "march_scheduler.h"   /* march_errno_now */

#include <errno.h>
#include <fcntl.h>
#if defined(__linux__)
#  include <netinet/udp.h>
#endif
#include <string.h>
#include <unistd.h>

#define SOCK_BUF (4 << 20)
#define RUN_MAX  65000       /* bytes of a run: with its headers, one IP packet at most */

int march_quic_addr_is_v4(const struct sockaddr_storage *a) {
    return a->ss_family == AF_INET || IN6_IS_ADDR_V4MAPPED(&((const struct sockaddr_in6 *)a)->sin6_addr);
}
int march_quic_addr_is_any(const struct sockaddr_storage *a) {
    if (a->ss_family == AF_INET) return ((const struct sockaddr_in *)a)->sin_addr.s_addr == htonl(INADDR_ANY);
    return IN6_IS_ADDR_UNSPECIFIED(&((const struct sockaddr_in6 *)a)->sin6_addr);
}

static void put_cmsg(struct msghdr *h, int level, int type, const void *p, size_t n) {
    struct cmsghdr *k = (struct cmsghdr *)(void *)((char *)h->msg_control + h->msg_controllen);
    k->cmsg_level = level;
    k->cmsg_type = type;
    k->cmsg_len = CMSG_LEN(n);
    memcpy(CMSG_DATA(k), p, n);
    h->msg_controllen += CMSG_SPACE(n);
}

static int same_addr(const struct sockaddr_storage *a, const struct sockaddr_storage *b) {
    if (a->ss_family != b->ss_family) return 0;
    if (a->ss_family == AF_INET) {
        const struct sockaddr_in *x = (const void *)a, *y = (const void *)b;
        return x->sin_port == y->sin_port && x->sin_addr.s_addr == y->sin_addr.s_addr;
    }
    const struct sockaddr_in6 *x = (const void *)a, *y = (const void *)b;
    return x->sin6_port == y->sin6_port && x->sin6_scope_id == y->sin6_scope_id
        && memcmp(&x->sin6_addr, &y->sin6_addr, sizeof x->sin6_addr) == 0;
}
static int same_path(const mq_path_t *a, const mq_path_t *b) {
    return same_addr(&a->remote, &b->remote) && same_addr(&a->local, &b->local);
}

/* The [k] datagrams from m[i] on, as one message: which of our addresses they
 * leave from, when the socket has them all, their congestion mark, and where the
 * kernel is to cut them. */
static void tx_header(march_quic_sock_t *s, march_quic_tx_t *b, int i, int k, struct msghdr *h, struct iovec *iov, march_quic_cmsg_t *ctl) {
    mq_path_t *p = &b->m[i].path;
    for (int j = 0; j < k; j++) iov[j] = (struct iovec){b->buf[i + j], b->m[i + j].len};
    memset(h, 0, sizeof *h);
    memset(ctl, 0, sizeof *ctl);
    h->msg_iov = iov;
    h->msg_iovlen = (size_t)k;
    if (!s->client) { h->msg_name = &p->remote; h->msg_namelen = p->remote_len; }
    h->msg_control = ctl;
    if (s->wildcard && !march_quic_addr_is_any(&p->local)) {
        if (p->local.ss_family == AF_INET) {
            struct in_pktinfo pi;
            memset(&pi, 0, sizeof pi);
            pi.ipi_spec_dst = ((struct sockaddr_in *)&p->local)->sin_addr;
            put_cmsg(h, IPPROTO_IP, IP_PKTINFO, &pi, sizeof pi);
        } else {
            struct in6_pktinfo pi;
            memset(&pi, 0, sizeof pi);
            pi.ipi6_addr = ((struct sockaddr_in6 *)&p->local)->sin6_addr;
            if (IN6_IS_ADDR_LINKLOCAL(&pi.ipi6_addr)) pi.ipi6_ifindex = ((struct sockaddr_in6 *)&p->remote)->sin6_scope_id;
            put_cmsg(h, IPPROTO_IPV6, IPV6_PKTINFO, &pi, sizeof pi);
        }
    }
    if (b->m[i].ecn && !atomic_load_explicit(&s->no_ecn, memory_order_relaxed)) {
        int tos = b->m[i].ecn;
        if (march_quic_addr_is_v4(&p->remote)) put_cmsg(h, IPPROTO_IP, IP_TOS, &tos, sizeof tos);
        else put_cmsg(h, IPPROTO_IPV6, IPV6_TCLASS, &tos, sizeof tos);
    }
#if defined(__linux__)
    if (k > 1) {
        uint16_t each = (uint16_t)b->m[i].len;
        put_cmsg(h, SOL_UDP, UDP_SEGMENT, &each, sizeof each);
    }
#endif
    if (h->msg_controllen == 0) h->msg_control = NULL;
}

/* How many datagrams from m[i] on can go as one run: to the same address, with
 * the same mark, and all as long as the first but the last, which may be
 * shorter. */
static int run_of(march_quic_sock_t *s, const march_quic_tx_t *b, int i) {
#if defined(__linux__)
    if (atomic_load_explicit(&s->no_gso, memory_order_relaxed)) return 1;
    const size_t each = b->m[i].len;
    const mq_path_t *p = &b->m[i].path;
    size_t total = each;
    int k = 1;
    for (; i + k < b->n; k++) {
        const mq_path_t *q = &b->m[i + k].path;
        size_t len = b->m[i + k].len;
        if (len > each || total + len > RUN_MAX || b->m[i + k].ecn != b->m[i].ecn || !same_path(p, q)) break;
        total += len;
        if (len < each) return k + 1;
    }
    return k;
#else
    (void)s; (void)b; (void)i;
    return 1;
#endif
}

int march_quic_sock_send(march_quic_sock_t *s, march_quic_tx_t *b) {
    struct iovec iov[MARCH_QUIC_TX_BATCH];
    march_quic_cmsg_t ctl[MARCH_QUIC_TX_BATCH];
    int run[MARCH_QUIC_TX_BATCH];            /* datagrams in each message */
#if defined(__linux__)
    struct mmsghdr mm[MARCH_QUIC_TX_BATCH];
#else
    struct { struct msghdr msg_hdr; } mm[MARCH_QUIC_TX_BATCH];
#endif
    int refused = -1;                        /* the datagram that was told of an old error */
    int single = 0;                          /* before this one, no runs: the network refused one */
    while (b->from < b->n) {
        int i = b->from, nm = 0;
        for (int k = i; k < b->n; k += run[nm++]) {
            run[nm] = k < single ? 1 : run_of(s, b, k);
            tx_header(s, b, k, run[nm], &mm[nm].msg_hdr, &iov[k], &ctl[nm]);
        }
#if defined(__linux__)
        int r = sendmmsg(s->fd, mm, (unsigned)nm, MSG_DONTWAIT);
#else
        int r = 0;
        while (r < nm && sendmsg(s->fd, &mm[r].msg_hdr, MSG_DONTWAIT) >= 0) r++;
        if (r == 0) r = -1;
#endif
        if (r > 0) { for (int k = 0; k < r; k++) b->from += run[k]; continue; }
        int e = march_errno_now();
        if (e == EINTR) continue;
        if (e == EAGAIN || e == EWOULDBLOCK || e == ENOBUFS) return 1;
        /* An ICMP error of an earlier datagram is told once, and then gone. */
        if (e == ECONNREFUSED && refused != i) { refused = i; continue; }
        if (run[0] > 1) {
            /* One of them may be too large for the path (the engine tries
             * sizes), and the rest are not.  EIO: this network device cannot. */
            single = i + run[0];
            if (e == EIO) atomic_store(&s->no_gso, 1);
            continue;
        }
        if (e == EINVAL && b->m[i].ecn && !atomic_exchange(&s->no_ecn, 1)) continue;
        b->from++;                           /* too large for this path, or no route */
    }
    return 0;
}

int march_quic_sock_recv(march_quic_sock_t *s, march_quic_rx_t *x) {
    x->n = 0; x->i = -1; x->at = x->step = 0;
    for (int i = 0; i < MARCH_QUIC_RX_BATCH; i++) {
        x->iov[i] = (struct iovec){x->buf[i], MARCH_QUIC_RX_SIZE};
        struct msghdr *h = &x->mm[i].msg_hdr;
        memset(h, 0, sizeof *h);
        h->msg_name = &x->from[i];
        h->msg_namelen = sizeof x->from[i];
        h->msg_iov = &x->iov[i];
        h->msg_iovlen = 1;
        h->msg_control = &x->ctl[i];
        h->msg_controllen = sizeof x->ctl[i];
    }
    for (int tries = 0;;) {
#if defined(__linux__)
        int n = recvmmsg(s->fd, x->mm, MARCH_QUIC_RX_BATCH, MSG_DONTWAIT, NULL);
#else
        int n = 0;
        ssize_t k = 0;
        while (n < MARCH_QUIC_RX_BATCH && (k = recvmsg(s->fd, &x->mm[n].msg_hdr, MSG_DONTWAIT)) >= 0) x->mm[n++].msg_len = (unsigned)k;
        if (n == 0) n = -1;
#endif
        if (n > 0) { x->n = n; return n == MARCH_QUIC_RX_BATCH; }
        int e = march_errno_now();
        /* Otherwise an ICMP error, which anyone can forge: the engine's own
         * timers decide. */
        if (e == EAGAIN || e == EWOULDBLOCK || ++tries > MARCH_QUIC_RX_BATCH) return 0;
    }
}

/* Turn to message [i]. */
static void rx_open(const march_quic_sock_t *s, march_quic_rx_t *x, int i) {
    struct msghdr *h = &x->mm[i].msg_hdr;
    mq_path_t *path = &x->path;
    uint8_t *ecn = &x->ecn;
    x->i = i;
    x->at = 0;
    x->step = x->mm[i].msg_len;
    memset(path, 0, sizeof *path);
    path->local = s->local;
    path->local_len = s->local_len;
    *ecn = 0;
    if (s->client) { path->remote = s->peer; path->remote_len = s->local_len; }
    else { path->remote = x->from[i]; path->remote_len = h->msg_namelen; }
    for (struct cmsghdr *k = CMSG_FIRSTHDR(h); k; k = CMSG_NXTHDR(h, k)) {
        if (k->cmsg_level == IPPROTO_IP && k->cmsg_type == IP_PKTINFO && s->wildcard && s->local.ss_family == AF_INET) {
            struct in_pktinfo pi;
            memcpy(&pi, CMSG_DATA(k), sizeof pi);
            ((struct sockaddr_in *)&path->local)->sin_addr = pi.ipi_addr;
        } else if (k->cmsg_level == IPPROTO_IPV6 && k->cmsg_type == IPV6_PKTINFO && s->wildcard) {
            struct in6_pktinfo pi;
            memcpy(&pi, CMSG_DATA(k), sizeof pi);
            ((struct sockaddr_in6 *)&path->local)->sin6_addr = pi.ipi6_addr;
        } else if (k->cmsg_level == IPPROTO_IP && (k->cmsg_type == IP_TOS || k->cmsg_type == IP_RECVTOS)) {
            *ecn = *(uint8_t *)CMSG_DATA(k) & 3;
        } else if (k->cmsg_level == IPPROTO_IPV6 && k->cmsg_type == IPV6_TCLASS) {
            int t;
            memcpy(&t, CMSG_DATA(k), sizeof t);
            *ecn = (uint8_t)(t & 3);
        }
#if defined(__linux__)
        else if (k->cmsg_level == SOL_UDP && k->cmsg_type == UDP_GRO) {
            int each;
            memcpy(&each, CMSG_DATA(k), sizeof each);
            if (each > 0) x->step = (size_t)each;
        }
#endif
    }
}

int march_quic_sock_next(const march_quic_sock_t *s, march_quic_rx_t *x, const mq_path_t **path, uint8_t *ecn,
                         const uint8_t **p, size_t *n) {
    while (x->i < 0 || x->at >= x->mm[x->i].msg_len) {
        if (x->i + 1 >= x->n) return 0;
        rx_open(s, x, x->i + 1);
        if (x->mm[x->i].msg_hdr.msg_flags & MSG_TRUNC) x->at = x->mm[x->i].msg_len;
    }
    size_t left = x->mm[x->i].msg_len - x->at;
    *path = &x->path;
    *ecn = x->ecn;
    *p = x->buf[x->i] + x->at;
    *n = left < x->step ? left : x->step;
    x->at += *n;
    return 1;
}

static void set_buffer(int fd, int force, int opt) {
    int v = SOCK_BUF;
#if defined(__linux__)
    if (setsockopt(fd, SOL_SOCKET, force, &v, sizeof v) == 0) return;   /* past rmem_max, when allowed */
#else
    (void)force;
#endif
    for (; v >= 65536; v /= 2) if (setsockopt(fd, SOL_SOCKET, opt, &v, sizeof v) == 0) return;
}
static void set_on(int fd, int level, int opt) { int one = 1; (void)setsockopt(fd, level, opt, &one, sizeof one); }

int march_quic_socket(int family) {
#if defined(__linux__)
    int fd = socket(family, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int probe = IP_PMTUDISC_PROBE;           /* never fragment; the engine finds the size */
    (void)setsockopt(fd, IPPROTO_IP, IP_MTU_DISCOVER, &probe, sizeof probe);
    if (family == AF_INET6) {
        probe = IPV6_PMTUDISC_PROBE;
        (void)setsockopt(fd, IPPROTO_IPV6, IPV6_MTU_DISCOVER, &probe, sizeof probe);
    }
    set_on(fd, SOL_UDP, UDP_GRO);
    set_buffer(fd, SO_RCVBUFFORCE, SO_RCVBUF);
    set_buffer(fd, SO_SNDBUFFORCE, SO_SNDBUF);
#else
    int fd = socket(family, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    fcntl(fd, F_SETFD, FD_CLOEXEC);
#  ifdef IP_DONTFRAG
    set_on(fd, IPPROTO_IP, IP_DONTFRAG);
#  endif
#  ifdef IPV6_DONTFRAG
    if (family == AF_INET6) set_on(fd, IPPROTO_IPV6, IPV6_DONTFRAG);
#  endif
    set_buffer(fd, 0, SO_RCVBUF);
    set_buffer(fd, 0, SO_SNDBUF);
#endif
    set_on(fd, IPPROTO_IP, IP_RECVTOS);
    if (family == AF_INET6) {
        int off = 0;
        (void)setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof off);
        set_on(fd, IPPROTO_IPV6, IPV6_RECVTCLASS);
        set_on(fd, IPPROTO_IPV6, IPV6_RECVPKTINFO);
    } else {
        set_on(fd, IPPROTO_IP, IP_PKTINFO);
    }
    return fd;
}
