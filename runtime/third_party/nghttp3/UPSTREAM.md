# Vendored nghttp3 (HTTP/3, RFC 9114, and QPACK, RFC 9204)

Source: https://github.com/ngtcp2/nghttp3
Tag: v1.20.0
Commit: e06a4e9d4e40880e396484c29db30413ac0ffaba
Tarball: nghttp3-1.20.0.tar.xz, SHA-256
f1a1e398cf4351e9f9949165cb8e5051888762e1c69dc0b0d47deb348d1d7864
License: MIT (see COPYING; lib/sfparse/COPYING for sfparse, also MIT)

Copied files:
- COPYING
- lib/*.c, lib/*.h, lib/includes/nghttp3/nghttp3.h
- lib/sfparse/ (structured field values, a submodule upstream; the release tarball has it)

Local modifications: none.

Ours, not upstream's:
- config.h, in place of the configure step
- lib/includes/nghttp3/version.h, generated from upstream's version.h.in

No March program links this yet: `runtime/march_h3_conn.c` is its only caller, and only
`test/test_h3_conn.c` builds that, through `scripts/quic-tls-test.sh --h3`. The plan is
`specs/plans/2026-12-28-quic-slice6-http3.md`.

Updating: `scripts/vendor-nghttp3.sh VERSION SHA256`, update this file, compare the source
list with upstream's lib/CMakeLists.txt and config.h with cmakeconfig.h.in, then run
`scripts/quic-tls-test.sh --h3 --sanitize`.
