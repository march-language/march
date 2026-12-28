/* runtime/march_quic_sock.c — see march_quic_sock.h. */
#include "march_quic_sock.h"
#include "march_scheduler.h"   /* march_errno_now */

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

#define SOCK_BUF (4 << 20)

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

/* Which of our addresses it leaves from, when the socket has them all, and its
 * congestion mark. */
static void tx_header(march_quic_sock_t *s, march_quic_tx_t *b, int i, struct msghdr *h, struct iovec *iov, march_quic_cmsg_t *ctl) {
    mq_path_t *p = &b->m[i].path;
    *iov = (struct iovec){b->buf[i], b->m[i].len};
    memset(h, 0, sizeof *h);
    memset(ctl, 0, sizeof *ctl);
    h->msg_iov = iov;
    h->msg_iovlen = 1;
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
    if (h->msg_controllen == 0) h->msg_control = NULL;
}

int march_quic_sock_send(march_quic_sock_t *s, march_quic_tx_t *b) {
    struct iovec iov[MARCH_QUIC_BATCH];
    march_quic_cmsg_t ctl[MARCH_QUIC_BATCH];
#if defined(__linux__)
    struct mmsghdr mm[MARCH_QUIC_BATCH];
#else
    struct { struct msghdr msg_hdr; } mm[MARCH_QUIC_BATCH];
#endif
    int refused = -1;                        /* the datagram that was told of an old error */
    while (b->from < b->n) {
        int i = b->from;
        for (int k = i; k < b->n; k++) tx_header(s, b, k, &mm[k].msg_hdr, &iov[k], &ctl[k]);
#if defined(__linux__)
        int r = sendmmsg(s->fd, mm + i, (unsigned)(b->n - i), MSG_DONTWAIT);
#else
        int r = 0;
        while (i + r < b->n && sendmsg(s->fd, &mm[i + r].msg_hdr, MSG_DONTWAIT) >= 0) r++;
        if (r == 0) r = -1;
#endif
        if (r > 0) { b->from += r; continue; }
        int e = march_errno_now();
        if (e == EINTR) continue;
        if (e == EAGAIN || e == EWOULDBLOCK || e == ENOBUFS) return 1;
        if (e == EINVAL && b->m[i].ecn && !atomic_exchange(&s->no_ecn, 1)) continue;
        /* An ICMP error of an earlier datagram is told once, and then gone. */
        if (e == ECONNREFUSED && refused != i) { refused = i; continue; }
        b->from++;                           /* too large for this path, or no route */
    }
    return 0;
}

int march_quic_sock_recv(march_quic_sock_t *s, march_quic_rx_t *x) {
    for (int i = 0; i < MARCH_QUIC_BATCH; i++) {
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
        int n = recvmmsg(s->fd, x->mm, MARCH_QUIC_BATCH, MSG_DONTWAIT, NULL);
#else
        int n = 0;
        ssize_t k = 0;
        while (n < MARCH_QUIC_BATCH && (k = recvmsg(s->fd, &x->mm[n].msg_hdr, MSG_DONTWAIT)) >= 0) x->mm[n++].msg_len = (unsigned)k;
        if (n == 0) n = -1;
#endif
        if (n > 0) return n;
        int e = march_errno_now();
        /* Otherwise an ICMP error, which anyone can forge: the engine's own
         * timers decide. */
        if (e == EAGAIN || e == EWOULDBLOCK || ++tries > MARCH_QUIC_BATCH) return 0;
    }
}

void march_quic_sock_path(const march_quic_sock_t *s, march_quic_rx_t *x, int i, mq_path_t *path, uint8_t *ecn) {
    struct msghdr *h = &x->mm[i].msg_hdr;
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
    }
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
