# QUIC layer: plan

Status: ngtcp2 chosen by the owner, 2026-12-22; the rest is a draft for review. Slice 1 is
built (`specs/progress/2026-12-22-quic-ngtcp2-vendored.md`), and so is slice 2
(`specs/progress/2026-12-23-quic-engine.md`); nothing after them is.
Slice 1 in steps: `2026-12-22-quic-slice1-ngtcp2.md`; slice 2: `2026-12-23-quic-slice2-engine.md`.
Written against `origin/main` at `20aa1e034`.
Replaces the sketch in Part 3 of `http2-http3-udp-plan.md`.
Tracking: `specs/todos/2026-12-22-quic-layer.md`.

## What this is

A general QUIC transport for March programs, `stdlib/quic.march`: encrypted connections over UDP
that carry many independent streams. HTTP/3 in `HttpServer` is its first consumer, and Bastion
gets HTTP/3 through that.

The owner asked for a QUIC layer, not only an HTTP/3 listener. The reason was not stated, so the
goals below are my reading of it.

### Goals

1. A March program can listen, connect, open and accept streams, and read and write them, from
   green threads, with backpressure and deadlines.
2. One protocol engine serves both that API and the HTTP event loop.
3. `HttpServer` serves HTTP/3 to the same plugs as HTTP/1.1 and HTTP/2, with every `Conn`
   accessor still telling the truth.
4. A program that does not use QUIC links none of it and needs no newer OpenSSL.
5. Hostile traffic is bounded from the first release, as it was for HTTP/2.

### Non-goals (v1)

- 0-RTT early data. It can be replayed, so it needs a per-handler opt-in. Resumption without
  0-RTT is in.
- WebSockets over HTTP/3 (RFC 9220), WebTransport, server push, multipath, a March HTTP/3 client.
- QUIC in the interpreter and for cross-compiled targets (see "Where it builds").
- An unencrypted mode. QUIC has none.
- Moving cluster links onto QUIC. The distributed design wants heartbeats that bulk traffic cannot
  delay, and QUIC streams fit that, but it is a separate decision.

## Decisions

### D1. Vendor ngtcp2; do not write our own QUIC

HTTP/2 was written in-house because its framing is about 2k lines with no deep algorithms. QUIC is
the opposite case: loss recovery, congestion control, packet protection, key updates, path
validation and connection ID management, with failures that show up only on bad networks.

| Option | Verdict |
|---|---|
| **ngtcp2 + nghttp3** (C, MIT) | **Chosen.** No sockets, threads or clock of its own: bytes and a timestamp in, bytes out. The core has no library dependencies |
| OpenSSL's own QUIC stack | No new code to vendor, but it wants to own the datagram I/O and gives less control over batching and timers. curl dropped its backend for it |
| quiche | Needs a Rust toolchain and brings BoringSSL into a program already linking OpenSSL |
| MsQuic | Runs its own threads and callbacks, against March's scheduler |
| quicly | Also does no I/O, and is proven at Fastly, but has few docs, no regular releases and only picotls for TLS |
| lsquic | Mature, with HTTP/3 built in, but wants BoringSSL beside the OpenSSL we link |
| picoquic | Aimed more at research and testing than at servers |
| In-house | Full control and no dependency, at the cost of owning congestion control and its security fixes |

Vendored under `runtime/third_party/ngtcp2` with an `UPSTREAM.md` naming the tag and commit, as
BLAKE3 and mlkem-native are. Distribution packages differ in version and in which TLS backend they
were built with, so a system ngtcp2 is not an option. The cost is ours to carry: someone must
follow ngtcp2's security releases.

The quicly, lsquic and picoquic rows are from general knowledge, not tested here.

**Pin: v1.27.0** (2026-12-20, commit `7e02290f4b90f7986eb7ff298e90e0cd30e10403`). It is two days old
as this is written, but it is the right one: it carries two OpenSSL-backend fixes (upstream PRs 2426
and 2449). Two security advisories have been published, both in qlog, both fixed before it. We do not
turn qlog on. nghttp3 is vendored at v1.20.0 beside it.

**Rules slice 1 taught us.** The engine must follow these. `test/test_quic_tls.c` exercises 2, 3, 4
and 6, and pins ngtcp2's own answer to 1; rule 5 is slice 2's to build and test.

1. Drop empty datagrams before ngtcp2 sees them. 1.27.0 refuses them, but 1.25 asserted, and the
   runtime is built with assertions on, so one empty UDP packet would have stopped a server.
2. Stream data must stay unchanged until acknowledged. Reusing a buffer early corrupts only
   retransmissions, so it shows up only under loss.
3. `NGTCP2_ERR_RETRY` and `NGTCP2_ERR_DROP_CONN` from a new server connection mean "forget this
   connection and wait"; they are normal under loss, not errors to report.
4. Call `SSL_set_shutdown(ssl, SSL_SENT_SHUTDOWN | SSL_RECEIVED_SHUTDOWN)` before `SSL_free`. QUIC
   has no TLS close_notify, and without this OpenSSL marks the session unusable, so resumption
   silently never happens.
5. Hold an early second half of a ClientHello for a moment. A post-quantum ClientHello fills two
   packets, and ngtcp2 answers `NGTCP2_ERR_RETRY` to the second one alone. Dropping it, as the test
   does, is correct but slow: with loss or reordering the client waits out its probe timer (about a
   second, then doubling) to send it again. Slice 2 buffers it, within the half-open limits.
6. Tear down in this order: clear the SSL app data, `ngtcp2_conn_del`, `ngtcp2_crypto_ossl_ctx_del`,
   `SSL_free`. ngtcp2's README requires the first step or an equivalent.

### D2. TLS comes from OpenSSL 3.5 or later

QUIC needs the TLS handshake without TLS records. OpenSSL exposes that
(`SSL_set_quic_tls_cbs`) from 3.5. ngtcp2 supports it through `crypto/ossl`, which **its README
still labels experimental**. That is the main risk in this plan. The spike below is encouraging,
not conclusive; slice 1 is built to settle it.

Fallbacks, in order:

1. **ngtcp2 with picotls**, which uses the existing OpenSSL only for cryptography. It would also lift
   the 3.5 floor. It adds a second TLS stack with its own certificate and ticket handling, so it is
   not the start.
2. **quicly**, only if ngtcp2 itself is the problem.

The probe must look for `openssl@3` before asking pkg-config, as `openssl_probe_flags` does. On a Mac
with Homebrew's `openssl@4`, pkg-config answers 4.1.0, which nothing here has been tested with.

**Slice 1's result: go.** All 15 cases of `scripts/quic-tls-test.sh` pass on ngtcp2 1.27.0,
unmodified, built with ASAN and UBSan, at 2,000 seeds per case: macOS arm64 with OpenSSL 3.6.3, and
Linux arm64 (Debian 13) with OpenSSL 3.5.10. No leaks on either. They also pass with the runtime's
`free`/`realloc` defines. Linux x86-64 (Ubuntu 26.04, OpenSSL 3.5.5) passes in the CI job `quic-tls`,
which runs fewer seeds.

### D3. The engine does no I/O and never touches the March heap

`runtime/march_quic_engine.{c,h}` follows the contract of `march_h2_conn.h`. The caller feeds
datagrams and the time, takes datagrams and the next deadline, and collects events. Two hosts use
it:

```
            stdlib Quic                          HttpServer
      green-thread endpoint driver            event-loop thread
      (march_quic.c, one per shard)        (march_http_evloop.c)
                  \                            /
                   march_quic_engine  (endpoint, CID table, connections)
                          |                    \
                 ngtcp2 + crypto/ossl       march_h3_conn (nghttp3)
```

This is also what makes it testable: loss, reordering and time are inputs.

### D4. One lock per connection; no lock is held across a park

- Each endpoint shard has one driver green thread: receive a batch, route each datagram by
  connection ID, feed it, run expired timers, send, then wait on the socket, a wake descriptor and
  the earliest deadline (`march_sched_wait_fds`).
- A stream write from any green thread takes the connection's lock, queues the data, builds the
  packets it may send, unlocks, then sends. It does not wait for the driver to be scheduled. It
  wakes the driver only when the connection's deadline moved earlier than the driver's wait.
- Readers and blocked writers park on per-stream waiter lists and are woken with
  `march_sched_wake`, whose wake permit already closes the check-then-park race.
- Under a connection lock: no March allocation, no March code, no park, no syscall.

ngtcp2 issues and retires connection IDs in the middle of reads and writes, so a write under one
connection's lock also changes the endpoint's ID table. The table and the endpoint's counters have
one lock of their own, taken last and held for a few instructions; the host supplies it.

The event loop needs no locks: a connection belongs to one loop thread, as HTTP/2 connections do.

### D5. Connection IDs carry the shard

With `SO_REUSEPORT`, Linux picks a socket by client address. When a phone moves from Wi-Fi to
cellular its packets reach a different shard. So the IDs we issue encode the owning shard
(masked with a per-process key, so they reveal nothing), and a shard that receives another's
datagram hands it over through a queue. A reuseport BPF program can remove the hop later.

macOS does not spread UDP across `SO_REUSEPORT` sockets the way Linux does, so it runs one shard.
That is fine for development and is documented.

## March API

Send and receive halves are separate types, so writing to a receive-only stream does not compile.

```march
mod Quic do
  opaque type Endpoint
  opaque type Connection
  opaque type SendStream
  opaque type RecvStream

  type QuicError
    = OpenFailed(String)
    | HandshakeFailed(String)
    | TransportError(Int, String)  -- the protocol was violated, by either side
    | PeerClosed(Int, String)      -- the peer's application code and reason
    | StreamReset(Int)             -- the peer abandoned the stream it was sending
    | StreamStopped(Int)           -- the peer will read no more of ours
    | IdleTimeout
    | TimedOut                     -- our deadline; the connection is still good
    | Closed

  fn listen(host, port, identity, config)  : Result(Result(Endpoint, QuicError), CapError)
  fn accept(endpoint, timeout_ms)          : Result(Connection, QuicError)
  fn connect(host, port, trust, config)    : Result(Result(Connection, QuicError), CapError)

  fn open_bi(conn, timeout_ms)             : Result((SendStream, RecvStream), QuicError)
  fn open_uni(conn, timeout_ms)            : Result(SendStream, QuicError)
  fn accept_bi(conn, timeout_ms)           : Result((SendStream, RecvStream), QuicError)
  fn accept_uni(conn, timeout_ms)          : Result(RecvStream, QuicError)

  fn write(s, data, timeout_ms)            : Result((), QuicError)
  fn finish(s)                             : Result((), QuicError)
  fn reset(s, code)                        : ()
  fn read(r, max_bytes, timeout_ms)        : Result(Option(String), QuicError)  -- None: finished
  fn stop(r, code)                         : ()

  fn peer_addr(conn) / alpn(conn) / stats(conn)
  fn close(conn, code, reason)             : ()
  fn close_endpoint(endpoint, drain_ms)    : ()
end
```

- **ALPN is required** in `config`; RFC 9001 makes a connection without one an error.
- **`write` returns when the data is queued**, not when it is acknowledged. It parks while the
  stream's send buffer is full. Data is copied into the engine, because ngtcp2 needs it unchanged
  until acknowledged.
- **Reading is what grants credit.** Flow-control windows open as the program reads, so a slow
  reader slows its peer instead of growing memory.
  The connection's window is shared, so a program that never reads some streams in the end stalls
  them all; the docs must say so.
- **Dropped handles are defined.** An unfinished `SendStream` resets, an unread `RecvStream` sends
  STOP_SENDING, a `Connection` closes with code 0.
- Four new handle kinds (10-13) join `march_handle.c`; `MARCH_HANDLE_MAX_KIND` and
  `lib/eval/eval_handle.ml` move with them. Their waits are waiter lists, not descriptors, so
  close must wake those lists rather than call `march_sched_fdwait_cancel`.
- **Capabilities (confirm in slice 3):** `listen` checks `IO.NetListen` on the port. `connect`
  checks `IO.NetConnect.TLS` on `host:port`, since that capability means "encrypted connections
  only" and QUIC always is.

QUIC datagrams (RFC 9221) come after streams, as `send_datagram` / `recv_datagram`.

## HTTP/3 in HttpServer

```march
HttpServer.new(443)
  |> HttpServer.tls(HttpServer.TlsFiles(cert, key))
  |> HttpServer.http3()          -- UDP 443 beside TCP 443, and Alt-Svc
```

`Protocol` gains `Http3`. `http3()` opens the UDP port with the same number and adds
`Alt-Svc: h3=":443"` to HTTP/1.1 and HTTP/2 responses, which is how browsers discover it. `Http3`
is refused at `listen` without `tls` or on the thread-pool server.

`march_h3_conn` wraps nghttp3 and hands the loop complete requests in the shape HTTP/2 uses, so
validation, limits and handler dispatch stay common.

**What does not carry over from HTTP/2, found in the code:**

1. **`Conn` accessors look the connection up by descriptor.** `peer_addr`, `scheme` and
   `http_version` all go through the TCP fd. HTTP/3 connections share one UDP fd, so unchanged
   they would answer `""`, `"http"` and `"HTTP/1.1"`. That is a security bug, not cosmetics:
   Bastion's `RateLimit` keys on `peer_addr`, so all HTTP/3 clients would share one bucket, and an
   app that sets its cookies' `Secure` flag from `scheme` would drop it. The conn's handle must
   carry its own peer address, scheme and version. **This lands first, as its own change, before any HTTP/3 request is served.**
2. **The timing wheel ticks every 32 ms** (`TW_TICK_MS`). QUIC loss detection and pacing need about
   1 ms or better. QUIC connections use the engine's own heap, on a loop thread of their own; the wheel stays as it is.
3. **Jobs point at a `conn_state_t`**, which is one TCP socket. The job's owner becomes "an HTTP/2
   or HTTP/3 connection" before HTTP/3 is added.
4. **The event loop is always linked and OpenSSL is not.** HTTP/3 goes through an ops table, as TLS
   does with `g_march_tls_ops`.

Certificates need no new work: `mts_slot_add_consumer` already exists for a QUIC stack to rebuild
its context on each reload.

## Where it builds

| Platform | OpenSSL | QUIC |
|---|---|---|
| macOS, Homebrew `openssl@3` | 3.6 | yes |
| Ubuntu 26.04 | 3.5 | yes |
| Alpine 3.22 and later, including `--static` | 3.5 | yes |
| Debian 13 | 3.5.10 | yes |
| Ubuntu 24.04 (CI runners, Bastion's release image) | 3.0.13 | **no** |
| Alpine 3.21 (March's release build image) | older than 3.5 | **no** |
| Cross targets (sysroot has 3.0.17) | 3.0 | **no** |

- A program that reaches `Quic` or `http3()` without OpenSSL 3.5 is a compile error naming the
  version found and the version needed. This is the existing rule for `Compress.Zstd`
  (`check_codecs_available`).
- The new members join the optional archive, with a new role in `runtime/sources.list`, so other
  programs do not link them.
- A binary built against 3.5 will not start on a host with an older libssl. Bastion's generated
  Dockerfile therefore moves to Ubuntu 26.04 when it offers HTTP/3.
- CI's Ubuntu 24.04 runners cannot build this, so the QUIC jobs use GitHub's `ubuntu-26.04` runner
  (OpenSSL 3.5.5). No container is needed.

## Security limits (required before release)

| Attack | Bound |
|---|---|
| Handshake flood from forged addresses | Retry once half-open connections pass a threshold; hard cap on both half-open and total |
| Using us to amplify traffic | At most 3x the bytes received until the address is validated (ngtcp2 enforces; test it) |
| Many streams opened and reset | Stream limits, plus a reset budget as in HTTP/2 (`max_resets`) |
| Memory held by slow or silent peers | Per-stream and per-connection windows, an endpoint-wide buffer cap, idle timeout |
| Tiny or overlapping fragments | Cap on out-of-order ranges per stream (ngtcp2's own, about 1,000) |
| Connection ID and path-change churn | Cap on active IDs; rate limit on path validation |
| Forged stateless resets | Tokens derived from a per-process secret |
| Header bombs (QPACK) | Same decoded-size limits as HPACK; small dynamic table; cap on blocked streams |

Every row gets a test, as in `specs/progress/2026-12-21-http2-hardening.md`.

## What the spike showed

A throwaway C program (not in the tree) ran a client and a server in one process, passing packets
through memory: ngtcp2 1.25.0, OpenSSL 3.6.3, Apple M3 Max.

| Checked | Result |
|---|---|
| Server handshake through `crypto/ossl` | works, with ALPN and the `X25519MLKEM768` group March already prefers |
| 256 MiB on one stream, to a clean finish | about 1 GiB/s with one thread doing both ends |
| Handshake cost | 0.69 ms of wall time for both ends together |
| Memory per idle connection | 119 KiB for a client and server pair, all freed at close |
| Leaks over 100 and 500 connections | none |

A second spike used a fake clock and a seeded lossy link, under ASAN and UBSan with Homebrew's LLVM
(the harness was instrumented; the Homebrew ngtcp2 and OpenSSL it linked were not):

| Case, 200 seeds each | Result |
|---|---|
| 256 KiB at 10% loss; handshake alone at 30% loss | all pass |
| Certificate with 300 names at 10% loss (a server flight of many packets) | all pass |
| HelloRetryRequest at 10% loss | all pass |
| Key update mid-transfer at 5% loss | all pass |
| 128 KiB with 20% duplicated and 5% lost packets | all pass |
| Session resumption (one run) | works, given rule 4 above |
| ALPN mismatch; untrusted certificate (one run each) | alerts 120 and 48 reach the peer |
| 1,000 connections freed part-way through a handshake | no sanitizer report |

Neither spike tested real sockets, Linux, certificate reload, migration or crafted hostile packets.
Both ends were ngtcp2, so a mistake made the same way on both sides would not show; slice 3's
interoperability test covers that. The throughput is a ceiling without system calls, not a forecast. The spike polled
the clock in a loop, so it says nothing about how deadlines rounded to 1 ms
(`march_sched_wait_fds`) would affect pacing. Slice 4 has to measure that.

## Slices

Each is one PR that leaves main working.

**1. Vendor and prove it.** ngtcp2 v1.27.0 and `crypto/ossl` in `third_party`, and a C test that runs
the spike's cases against our own instrumented build, on Linux and macOS. The compiler is not touched,
so no program changes. Steps: `2026-12-22-quic-slice1-ngtcp2.md`.
*Done when* that test is green on both. **Go or no-go on D2.**

**2. Engine.** `march_quic_engine`: endpoint, ID table, accept, Retry, version negotiation,
stateless reset, streams, flow control, close, limits. Tested in C against a simulated network with
seeded loss, reordering, duplication and delay, and a fake clock.
*Done when* 10,000 seeded runs at up to 10% loss deliver every byte, every limit above has a test,
and a libFuzzer target runs nightly.

**3. `Quic` in the stdlib.** Driver, locks, waiters, handles, capabilities, API and docs. One shard.
Also the compiler side, which needs a first QUIC builtin to act on: the OpenSSL 3.5 probe and compile
error, the `sources.list` role, and the ngtcp2 objects in the optional archive (`archived_members`).
The objects are compiled only for a program that reaches QUIC.
*Done when* a program without QUIC links exactly what it did before; an echo server passes with 1,000 connections of 10 streams each; closing any handle
wakes whoever is parked on it; it is clean under TSAN; and it interoperates with one independent
implementation in both directions.

**4. Shards and speed.** *Done for HTTP/3: `specs/progress/2026-12-29-quic-shards-and-speed.md`. `Quic` has GSO and
GRO, and still one shard.* Shard-carrying IDs, handover between shards, GSO and GRO, finer deadlines
if measurement calls for them.
*Done when* a client changing address mid-transfer keeps its connection, and throughput and CPU
per GiB on Linux are recorded.

**5. Conn metadata.** *Done: `specs/progress/2026-12-27-conn-metadata-on-handle.md`.* Peer address,
scheme and version move from the fd to the conn's handle.
No QUIC needed; it can run alongside 1 to 4.
*Done when* HTTP/1.1 and HTTP/2 tests pass with the fd lookups gone.

**6. HTTP/3.** nghttp3, `march_h3_conn`, event loop hosting, `http3()`, Alt-Svc, certificate
reload, graceful stop. In three parts: `2026-12-28-quic-slice6-http3.md`.
*Done when* a browser moves to HTTP/3 through Alt-Svc on a public host; the HTTP/2 end-to-end
suite passes over HTTP/3; `peer_addr` and `scheme` are checked over it; and h3spec passes, with any
exception listed.

**7. Bastion.** `with_http3`, the release image, docs. Bastion's `Opts` needs one more field.
*Done when* Bastion's suite passes over HTTP/3, including a rate-limit test with two clients, and
WebSockets still work over HTTP/1.1 from a page loaded over HTTP/3.

**Later:** datagrams, 0-RTT for handlers that opt in, reuseport BPF, an HTTP/3 client.

Order: 1, 2, 3 in sequence, then 5, 6, 7, and 4 last: HTTP/3 is the first use of QUIC (owner,
2026-12-27). Slice 6 measures pacing, and takes the finer deadlines from slice 4 if it needs them.

## Risks

| Risk | Response |
|---|---|
| ngtcp2's OpenSSL backend is experimental | Slice 1 decides; picotls is the fallback |
| UDP costs more CPU than TCP, so HTTP/3 may benchmark below HTTP/2 | Expected on a fast LAN. The gain is on lossy and mobile networks; measure both and publish both |
| Coarse deadlines limit fast connections | Measure in slice 4; the poller can take microseconds |
| UDP 443 is blocked on some networks | HTTP/1.1 and HTTP/2 stay on; `Http3` is never offered alone |
| Following upstream security fixes | `UPSTREAM.md` and a one-command update script; a scheduled check for new releases before slice 3 ships |
| Reachable `assert`s in ngtcp2 stop the process (1.25 had one) | Rule 1 above; the slice 2 fuzzer runs with assertions on |

## Questions for the owner

1. **What is the first use besides HTTP/3?** If there is none yet, slice 6 should come before 4.
   *Answered 2026-12-27: HTTP/3 primarily, so 6 comes before 4.*
2. **Is OpenSSL 3.5 an acceptable floor for QUIC programs?** My answer is yes. The alternative is
   picotls from the start.
3. **Is there a public host to test on?** Alt-Svc needs a real certificate, and forgepm sits behind
   a Cloudflare Tunnel, which carries no QUIC to the origin server for browsers.
   *Answered 2026-12-28: forgepm, later, on a name that does not go through the tunnel.*
