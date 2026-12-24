# QUIC slice 2: the engine. Implementation plan

> For agentic workers: execute with superpowers:executing-plans, task by task.

**Goal:** `runtime/march_quic_engine.{c,h}`: a QUIC endpoint, client or server, that does no I/O.

**Architecture:** the host feeds datagrams and the time; the engine returns datagrams, the next
deadline and events. One endpoint owns an ID table and its connections; each connection wraps one
`ngtcp2_conn` and one `SSL`. Stream data is copied in and kept until acknowledged.

**Spec:** `2026-12-22-quic-layer-plan.md` (D1's rules, D3, D4, "Security limits").

## Global constraints

- No March heap, no sockets, no threads, no clock. `now` is in nanoseconds and never goes back.
- ngtcp2 1.27.0 as vendored, unmodified; OpenSSL 3.5 or later (3.x).
- C11, `-Wall -Wextra` clean, assertions on, clean under ASAN and UBSan.
- The compiler and `runtime/sources.list` consumers are not touched: no March program links this
  until slice 3. If `check-runtime-sources.sh` wants the files listed, list them as not linked.
- Commits carry no attribution lines.

## Locking contract (what slice 3 relies on)

- `mq_conn_*` and `mq_stream_*` need only that connection's lock.
- `mq_feed`, `mq_tick`, `mq_accept` and `mq_connect` belong to the endpoint's one driver.
- The ID table, half-open count and buffered-byte count are guarded by `cfg.lock`/`cfg.unlock`,
  taken last, never held across a call out of the engine.

## Limits (defaults; each is a config field and has a test)

| Field | Default | On reaching it |
|---|---|---|
| `max_conns` | 10,000 | a new Initial is dropped |
| `max_half_open` | 1,000 | a new Initial is dropped |
| `retry_half_open` | 100 | a new Initial without a valid token gets a Retry |
| `max_streams_bidi`, `max_streams_uni` | 100 each | ngtcp2 closes the connection |
| `stream_window`, `conn_window` | 256 KiB, 1 MiB | the peer waits until the program reads |
| `max_send_buffer` | 256 KiB a stream | a write takes only what fits |
| `max_buffered` | 256 MiB an endpoint | writes take nothing; no new connections |
| `max_resets` | 1,000 per 30 s | the connection closes (transport code `INTERNAL_ERROR`) |
| `max_paths` | 32 path validations per 30 s, about 10 changes of address | the connection closes |
| `max_early` | 64 datagrams an endpoint, 100 ms | an early second half of a ClientHello is answered with a Retry |
| `handshake_ms`, `idle_ms` | 10 s, 30 s | the connection ends |

ngtcp2 bounds out-of-order ranges (about 1,000 a stream) and active IDs itself; tests check both.

## Review focus

1. A datagram for a connection the host has already freed: ignored or a stateless reset, no use
   after free.
2. The peer resets a stream the host still writes to: the write reports it; buffered bytes are
   returned to the endpoint's count.
3. A connection closed by the host with data still queued: memory returns to zero.
4. A Retry token replayed from another address, or after it expires: refused.
5. The host never reads: memory stays within `conn_window`, and other connections proceed.

## Tasks

### Task 1: endpoint, handshake, streams, close

Files: create `runtime/march_quic_engine.{h,c}`, `test/test_quic_engine.c`; rename nothing;
`scripts/quic-tls-test.sh` gains `--engine` to build and run the engine test instead.

- [x] Write `test_quic_engine.c`: a simulated network joining two endpoints, with seeded loss,
      duplication, reordering and delay. Cases: `handshake`, `echo` (10 streams of 64 KiB each way),
      `uni`, `reset`, `stop`, `close_code` (the application code and reason reach the peer),
      `idle`, `backpressure` (a full send buffer takes 0, then reports writable), `slow_reader`
      (the sender stalls at the window), `early_half` (the second ClientHello packet first; done
      without a probe timeout), `host_frees_early`.
- [x] Run it. Expected: does not link.
- [x] Implement the engine to the header.
- [x] Run with `--sanitize`. Expected: every case `ok`; `mq_buffered` is 0 after each.
- [x] Commit.

### Task 2: limits and stateless answers

- [x] Cases: `retry`, `retry_token_wrong_addr`, `retry_token_expired`, `half_open_cap`,
      `conn_cap`, `amplification` (at most 3x received before validation), `version_negotiation`,
      `stateless_reset` (a restarted server's reset ends the client; a forged one does not),
      `reset_flood`, `path_flood`, `migration` (a client's new address keeps the connection),
      `buffer_cap`, `fragments`, `cid_churn`. Watch each fail with its limit off.
- [x] Implement. Run with `--sanitize`. Expected: every case `ok`.
- [x] Commit.

### Task 3: many seeds, the fuzzer, CI

- [x] `echo` at up to 10% loss with 10,000 seeds, split across processes. Expected: all bytes, no leak.
- [x] `test/fuzz_quic.c` and `scripts/fuzz-quic.sh`, after `fuzz_h2`: the input is a script of
      datagrams (raw, or sealed as valid Initials), time steps and host calls. A standalone mode
      runs in `runtest`; the nightly job runs ten minutes.
- [x] Wire `--engine` into `test/dune` and the `quic-tls` job; progress note; todo; docs lint.
- [x] Commit, then one fresh review of the branch and one fix pass.
