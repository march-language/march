/* runtime/march_quic_sock.h — the UDP side of QUIC: a socket set up for it, and
 * datagrams sent and received in batches with their addresses and congestion
 * marks.  On Linux a run of datagrams to one address crosses the kernel as one
 * (UDP_SEGMENT, UDP_GRO).  Nothing here waits.  Used by march_quic.c, whose driver parks, and by
 * march_h3_host.c on an event loop. */
#ifndef MARCH_QUIC_SOCK_H
#define MARCH_QUIC_SOCK_H

#ifndef _GNU_SOURCE
#  define _GNU_SOURCE        /* sendmmsg, struct in6_pktinfo */
#endif
#if defined(__APPLE__) && !defined(__APPLE_USE_RFC_3542)
#  define __APPLE_USE_RFC_3542        /* IPV6_PKTINFO */
#endif

#include "march_quic_engine.h"

#include <netinet/in.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/uio.h>

#define MARCH_QUIC_TX_BATCH 64        /* datagrams sent at once */
#define MARCH_QUIC_RX_BATCH 16        /* messages received at once */
#if defined(__linux__)
#  define MARCH_QUIC_RX_SIZE 65536    /* a message is a run of datagrams (UDP_GRO) */
#else
#  define MARCH_QUIC_RX_SIZE 2048     /* more than we let a peer send at once */
#endif

typedef struct {
    int fd;
    int client;                              /* connected to [peer] */
    int wildcard;                            /* bound to every address */
    struct sockaddr_storage local, peer;     /* peer: a client's */
    socklen_t local_len;
    atomic_int no_ecn;                       /* the kernel refuses to mark */
    atomic_int no_gso;                       /* or to cut a run into datagrams */
} march_quic_sock_t;

typedef struct {
    int n, from;                             /* m[from..n) are still to go */
    struct { size_t len; uint8_t ecn; mq_path_t path; } m[MARCH_QUIC_TX_BATCH];
    uint8_t buf[MARCH_QUIC_TX_BATCH][MQ_MAX_DATAGRAM];
} march_quic_tx_t;

typedef union { struct cmsghdr h; char b[CMSG_SPACE(sizeof(struct in6_pktinfo)) + 2 * CMSG_SPACE(sizeof(int))]; } march_quic_cmsg_t;

typedef struct {
#if defined(__linux__)
    struct mmsghdr mm[MARCH_QUIC_RX_BATCH];
#else
    struct { struct msghdr msg_hdr; unsigned msg_len; } mm[MARCH_QUIC_RX_BATCH];
#endif
    struct iovec iov[MARCH_QUIC_RX_BATCH];
    struct sockaddr_storage from[MARCH_QUIC_RX_BATCH];
    march_quic_cmsg_t ctl[MARCH_QUIC_RX_BATCH];
    int n, i;                                /* messages; the one being read */
    size_t at, step;                         /* in it: the next datagram, and how long each is */
    mq_path_t path;                          /* its */
    uint8_t ecn;
    uint8_t buf[MARCH_QUIC_RX_BATCH][MARCH_QUIC_RX_SIZE];
} march_quic_rx_t;

/* A non-blocking UDP socket, not yet bound.  -1 with errno. */
int march_quic_socket(int family);
int march_quic_addr_is_any(const struct sockaddr_storage *a);
/* An IPv4 address, also one written as IPv6 (::ffff:a.b.c.d). */
int march_quic_addr_is_v4(const struct sockaddr_storage *a);

/* Send b->m[b->from..n), moving [from] on.  0: all are gone (those the network
 * refused are lost, as they could be anywhere on their way); 1: the socket has
 * no room for m[from]. */
int march_quic_sock_send(march_quic_sock_t *s, march_quic_tx_t *b);

/* Receive up to a batch.  1: there may be more in the socket. */
int march_quic_sock_recv(march_quic_sock_t *s, march_quic_rx_t *x);
/* The next datagram of the batch, with where it came from and arrived at, and
 * its mark.  0: that was all.  [*path] and [*p] stay until the next call. */
int march_quic_sock_next(const march_quic_sock_t *s, march_quic_rx_t *x, const mq_path_t **path, uint8_t *ecn,
                         const uint8_t **p, size_t *n);

#endif
