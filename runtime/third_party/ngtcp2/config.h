/* March's config.h for ngtcp2, in place of upstream's configure step.
 * Only what the vendored sources read.  Linux and macOS, little-endian. */
#ifndef MARCH_NGTCP2_CONFIG_H
#define MARCH_NGTCP2_CONFIG_H

#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__
#  error "runtime/third_party/ngtcp2/config.h describes little-endian targets only"
#endif

#define HAVE_ARPA_INET_H 1
#define HAVE_NETINET_IN_H 1
#define HAVE_UNISTD_H 1

#if defined(__linux__)
#  define HAVE_ENDIAN_H 1
#  define HAVE_BYTESWAP_H 1
#  define HAVE_DECL_BE64TOH 1
#  define HAVE_DECL_BSWAP_64 1
#  define HAVE_EXPLICIT_BZERO 1
#elif defined(__APPLE__)
/* ngtcp2_net.h swaps bytes with libkern/OSByteOrder.h here. */
#  define HAVE_DECL_BE64TOH 0
#  define HAVE_DECL_BSWAP_64 0
#  define HAVE_MEMSET_S 1
#else
#  error "runtime/third_party/ngtcp2/config.h: unknown platform"
#endif

#endif /* MARCH_NGTCP2_CONFIG_H */
