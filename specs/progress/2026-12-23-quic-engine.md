# QUIC slice 2: the engine

Plan: `specs/plans/2026-12-23-quic-slice2-engine.md`. Design:
`specs/plans/2026-12-22-quic-layer-plan.md` (D3, D4, "Security limits").

- `runtime/march_quic_engine.{c,h}`: a QUIC endpoint, client or server, on ngtcp2 and OpenSSL. No I/O,
  clock, threads or March heap. The header is the contract, locking included.
- `test/test_quic_engine.c`: 42 cases on a simulated network. The test build seals frames of its own
  choosing, so a client can break the rules with valid keys. Every case checks the lock hooks.
- `test/test_quic_threads.c`: the locking contract with real threads: a driver for each endpoint, and a
  worker for each of 12 connections. Under ThreadSanitizer in CI.
- `test/fuzz_quic.c`, `scripts/fuzz-quic.sh`: a script of forged packets, damaged datagrams, time,
  address changes and host calls. Nightly as `fuzz-quic`; seeded inputs in `runtest`.
- `scripts/quic-tls-test.sh --engine`, `--threads` and `--fuzz`; `@test/runtest-quic-engine`; the
  `quic-tls` CI job.

No March program links it yet; slice 3 does that.

Results on macOS arm64: every case under ASAN and UBSan; the thread test under ThreadSanitizer; 10,000
seeds of 10 echo streams at 1 to 10% loss, every byte delivered; about 206,000 fuzzed inputs with no
failure. Linux: only what CI runs. 26 changes that each switch off one limit or fix all fail a case.

What the tests changed:

- A stateless reset has a random connection ID, so the first version dropped it as unknown and the
  client waited out its idle timeout. Resets are now found by their token.
- One change of address starts about three path validations, so `max_paths` is 32, not 16.
- The server answers each packet of a two-packet ClientHello with a Retry. It keeps no state, so this
  is right; ngtcp2's client ignores the second.

What a fresh review changed, all of it missed by the first 33 cases and the fuzzer:

- Two ordinary host calls between events (stopping a stream just heard of; finishing one the peer then
  stops) hit an assertion. The fuzzer now makes calls between events.
- A thread that read the clock, then waited for a connection's lock, took ngtcp2 back in time, which
  it asserts against. Times are now brought up under the lock.
- A forged first packet whose connection failed at once lingered without counting towards Retry, so
  12,000 of them filled the table. A connection that fails before the host has it is now dropped at
  once, and such failures count towards Retry for a second.
- The engine could take a connection's lock and never release it. It now takes one only for
  connections the host owns.
- With the connection's window used up, one stream held back every other, an end of stream included.

For slice 3:

- The host must end both sides of every stream (finish or reset; read to the end, or stop). Until it
  does, the peer does not get that stream's slot back.
- Queued bytes of a stream the peer has stopped are held until the stream closes, as ngtcp2 asks.
- A call on a connection can bring the endpoint's deadline forward, so it must wake the driver.
