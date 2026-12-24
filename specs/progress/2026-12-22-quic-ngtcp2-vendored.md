# QUIC slice 1: ngtcp2 vendored and tested over OpenSSL

Plan: `specs/plans/2026-12-22-quic-slice1-ngtcp2.md`. Design:
`specs/plans/2026-12-22-quic-layer-plan.md` (D1, D2).

- `runtime/third_party/ngtcp2`: ngtcp2 1.27.0 and its OpenSSL backend, unmodified, with our own
  `config.h`. `scripts/vendor-ngtcp2.sh VERSION SHA256` fetches, checks and copies a release.
- `test/quic_sim.{c,h}`: a client and a server in one process on a simulated link. Time is an input;
  loss, duplication and jitter come from a seed.
- `test/test_quic_tls.c`: 15 cases. `scripts/quic-tls-test.sh` builds and runs them; it needs OpenSSL
  3.5 or later (3.x) and prints SKIP without it. In `runtest` as `@test/runtest-quic-tls`.
- CI: the `quic-tls` job (ubuntu-26.04), when these files change.

No March program changes: the compiler does not build or link ngtcp2 until slice 3.

Result, at 2,000 seeds per case under ASAN and UBSan: all pass on macOS arm64 (OpenSSL 3.6.3) and
Linux arm64 (Debian 13, OpenSSL 3.5.10), no leaks. Linux x86-64 (Ubuntu 26.04, OpenSSL 3.5.5) passes in CI at the default seed count.

Three expectations in the plan were wrong, and the tests differ from it there:

- At 30% loss an unlucky seed can outlast the 60 s idle timeout, because ngtcp2 will not start a
  connection from the second packet of a post-quantum ClientHello. The lossy cases get an hour of
  simulated time, and the engine should hold such a packet (rule 5 in the design).
- Counting key derivations does not show that a key update happened: the count lags the switch. The
  case checks instead that the client switched keys with stream data still to send.
- ngtcp2 1.25 asserted on an empty datagram; 1.27.0 refuses it. The case now pins ngtcp2's own
  behaviour, not a filter in the test.
