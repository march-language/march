/* runtime/march_quic_sock.h — the UDP side of QUIC: a socket set up for it, and
 * datagrams sent and received in batches with their addresses and congestion
 * marks.  Nothing here waits.  Used by march_quic.c, whose driver parks, and by
 * march_h3_host.c on an event loop. */
#ifndef MARCH_QUIC_SOCK_H
#define MARCH_QUIC_SOCK_H

#ifndef _GNU_SOURCE
#  define _GNU_SOURCE        /* sendmmsg, struct in6_pktinfo */
#endif

#include "march_quic_engine.h"

#include <netinet/in.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/uio.h>

#define MARCH_QUIC_BATCH   16         /* datagrams a system call sends or receives */
#define MARCH_QUIC_RX_SIZE 2048       /* more than we let a peer send at once */

typedef struct {
    int fd;
    int client;                              /* connected to [peer] */
    int wildcard;                            /* bound to every address */
    struct sockaddr_storage local, peer;     /* peer: a client's */
    socklen_t local_len;
    atomic_int no_ecn;                       /* the kernel refuses to mark */
} march_quic_sock_t;

typedef struct {
    int n, from;                             /* m[from..n) are still to go */
    struct { size_t len; uint8_t ecn; mq_path_t path; } m[MARCH_QUIC_BATCH];
    uint8_t buf[MARCH_QUIC_BATCH][MQ_MAX_DATAGRAM];
} march_quic_tx_t;

typedef union { struct cmsghdr h; char b[CMSG_SPACE(sizeof(struct in6_pktinfo)) + CMSG_SPACE(sizeof(int))]; } march_quic_cmsg_t;

typedef struct {
#if defined(__linux__)
    struct mmsghdr mm[MARCH_QUIC_BATCH];
#else
    struct { struct msghdr msg_hdr; unsigned msg_len; } mm[MARCH_QUIC_BATCH];
#endif
    struct iovec iov[MARCH_QUIC_BATCH];
    struct sockaddr_storage from[MARCH_QUIC_BATCH];
    march_quic_cmsg_t ctl[MARCH_QUIC_BATCH];
    uint8_t buf[MARCH_QUIC_BATCH][MARCH_QUIC_RX_SIZE];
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

/* Receive up to a batch.  How many; 0 when there is nothing.  One whose
 * msg_flags has MSG_TRUNC is to be ignored. */
int march_quic_sock_recv(march_quic_sock_t *s, march_quic_rx_t *x);
/* Where datagram [i] of [x] came from and arrived at, and its mark. */
void march_quic_sock_path(const march_quic_sock_t *s, march_quic_rx_t *x, int i, mq_path_t *path, uint8_t *ecn);

#endif
