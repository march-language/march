# QUIC slice 3: the `Quic` module

Plan: `specs/plans/2026-12-27-quic-slice3-stdlib.md`. Design:
`specs/plans/2026-12-22-quic-layer-plan.md`.

- `runtime/march_quic.c`: the host of the slice 2 engine. One daemon green thread for each endpoint
  receives and runs timers; any thread sends. Handle kinds 10 to 13; a closed handle wakes whoever is
  parked on it (`march_handle_set_canceller`).
- `stdlib/quic.march`: the API, `cap verified`, with a `_closed` lemma for each call that waits.
- `bin/stage_backend.ml`: a program that calls a `quic_*` builtin gets a third runtime archive (the host,
  the engine, ngtcp2). It needs OpenSSL 3.5 or later (3.x), checked before compiling, and no `--target`.
  Other programs link what they did. `MARCH_OPENSSL_PREFIX=DIR` names an OpenSSL; it is part of the cache
  key.
- The REPL's runtime has `march_quic.c` without `MARCH_QUIC`: every call answers that it needs a compiled
  program. The interpreter raises an error that says so.
- `scripts/quic-march-test.sh` (CI job `quic-march`) runs `test/quic/*.march`: 55 checks of closing and
  errors, 1,000 connections of 10 streams, idle connections, everything ending at once, and aioquic
  1.10.0 as client and as server. Plain, ASAN with UBSan, TSAN.

Results on Linux x86_64: the 1,000 connections take about 2 s and 280 MB, both ends in one process.

Found on the way:

- The driver used all of a processor while a closed connection waited out its closing period: it only
  published that it was asleep when no connection was over. The idle test holds it to 1 s of processor
  time (4 s with the bug, 0.2 s without).
- Under TSAN a green thread could crash when the preemption tick came near a page boundary: TSAN runs a
  deferred signal handler with every signal blocked, so the stack cannot grow by a fault. TSAN builds
  now touch the first 64 KiB of the stack when a green thread starts.

- A file that declares only tests, compiled without `--test`, has no roots, so the whole stdlib is
  emitted and it seemed to use QUIC: with an older OpenSSL it was refused (`cap_ceiling` caught it).
  Such a build now links `march_quic.c` without the engine (`keeps_whole_stdlib`).

What a fresh review found, all fixed:

- A writer blocked because the whole endpoint was full (`max_buffered`) could sleep until the next packet:
  only the driver looks for room, and nobody woke it.
- `Quic.alpn` could answer `""` just after `Quic.accept`.
- For a moment after the peer closed, a call could answer `Closed` instead of `PeerClosed`. There is no
  test that catches this one: the moment is too short.
- Connections that ended before anyone accepted them stayed in the accept queue for ever.
- A negative window in `QuicConfig` was an assertion failure in ngtcp2. Every limit is now checked.
- An OpenSSL prefix with `lib64` passed the version check and then linked the system's library.

Not covered: `--static` with `Quic` (it needs a musl host with OpenSSL 3.5, such as Alpine), and macOS.
