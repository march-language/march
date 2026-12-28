/* March's config.h for nghttp3, in place of upstream's configure step.
 * Only what the vendored sources read.  Linux and macOS, little-endian. */
#ifndef MARCH_NGHTTP3_CONFIG_H
#define MARCH_NGHTTP3_CONFIG_H

#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ != __ORDER_LITTLE_ENDIAN__
#  error "runtime/third_party/nghttp3/config.h describes little-endian targets only"
#endif

#define HAVE_ARPA_INET_H 1
#define HAVE_NETINET_IN_H 1
#define HAVE_UNISTD_H 1
/* nghttp3 seeds its stream table from this clock; without it, from whole seconds. */
#define HAVE_CLOCK_GETTIME 1
#define HAVE_DECL_CLOCK_MONOTONIC 1

#if defined(__linux__)
#  define HAVE_ENDIAN_H 1
#  define HAVE_BYTESWAP_H 1
#  define HAVE_DECL_BE64TOH 1
#  define HAVE_DECL_BSWAP_64 1
#elif defined(__APPLE__)
/* nghttp3_conv.h swaps bytes with libkern/OSByteOrder.h here. */
#  define HAVE_DECL_BE64TOH 0
#  define HAVE_DECL_BSWAP_64 0
#else
#  error "runtime/third_party/nghttp3/config.h: unknown platform"
#endif

#endif /* MARCH_NGHTTP3_CONFIG_H */
