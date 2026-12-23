# Vendored ngtcp2 (QUIC, RFC 9000)

Source: https://github.com/ngtcp2/ngtcp2
Tag: v1.27.0
Commit: 7e02290f4b90f7986eb7ff298e90e0cd30e10403
Tarball: ngtcp2-1.27.0.tar.xz, SHA-256
47a45831928b84f6829834326820b25ecc5728a4971dd1b0cbd7dd4aed99c4d7
License: MIT (see COPYING)

Copied files:
- COPYING
- lib/*.c, lib/*.h, lib/includes/ngtcp2/ngtcp2.h
- crypto/shared.c, crypto/shared.h
- crypto/ossl/ossl.c (the OpenSSL backend; upstream calls it experimental)
- crypto/includes/ngtcp2/ngtcp2_crypto.h, ngtcp2_crypto_ossl.h

Local modifications: none.

Ours, not upstream's:
- config.h, in place of the configure step
- lib/includes/ngtcp2/version.h, generated from upstream's version.h.in

No March program links this yet: only `test/test_quic_tls.c` builds it, through
`scripts/quic-tls-test.sh`. (The compiler's cache key covers every file under
runtime/, so an update here does invalidate cached binaries.) The plan is
`specs/plans/2026-12-22-quic-layer-plan.md`; its section D1 lists the rules a
caller has to follow (empty datagrams, buffer lifetime, teardown order).

The OpenSSL backend needs OpenSSL 3.5 or later. qlog stays off: both of
ngtcp2's published security advisories so far were in it.

Updating: `scripts/vendor-ngtcp2.sh VERSION SHA256`, update this file, compare
the source list with upstream's lib/CMakeLists.txt and config.h with
cmakeconfig.h.in, then run `scripts/quic-tls-test.sh --sanitize`.
