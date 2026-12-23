# QUIC slice 2: the engine

Plan: `specs/plans/2026-12-23-quic-slice2-engine.md`. Design:
`specs/plans/2026-12-22-quic-layer-plan.md` (D3, D4, "Security limits").

- `runtime/march_quic_engine.{c,h}`: a QUIC endpoint, client or server, on ngtcp2 and OpenSSL. No I/O,
  clock, threads or March heap. The header is the contract, locking included.
- `test/test_quic_engine.c`: 33 cases on a simulated network, one or more for each limit. The test
  build seals frames of its own choosing, so a client can break the rules with valid keys.
- `test/fuzz_quic.c`, `scripts/fuzz-quic.sh`: a script of forged packets, damaged datagrams, time,
  address changes and host calls. Nightly as `fuzz-quic`; seeded inputs in `runtest`.
- `scripts/quic-tls-test.sh --engine` and `--fuzz`; `@test/runtest-quic-engine`; the `quic-tls` CI job.

No March program links it yet; slice 3 does that.

Results on macOS arm64: every case under ASAN and UBSan; 10,000 seeds of 10 echo streams at 1 to 10%
loss, every byte delivered; about 257,000 fuzzed inputs with no failure. Each limit was switched off
in turn, and its test failed.

What the tests changed:

- A stateless reset has a random connection ID, so the first version dropped it as unknown and the
  client waited out its idle timeout. Resets are now found by their token.
- One change of address starts about three path validations, so `max_paths` is 32, not 16.
- The server answers each packet of a two-packet ClientHello with a Retry. It keeps no state, so this
  is right; ngtcp2's client ignores the second.

For slice 3:

- The host must end both sides of every stream (finish or reset; read to the end, or stop). Until it
  does, the peer does not get that stream's slot back.
- Queued bytes of a stream the peer has stopped are held until the stream closes, as ngtcp2 asks.
- The locking contract is written, not tested: every test so far has one thread.
