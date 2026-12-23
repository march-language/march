# HTTP/2, HTTP/3, and UDP Transport Plan

## Overview

This plan extends March's networking stack beyond HTTP/1.1 with:

- **Part 1 — TLS Foundation**: OpenSSL-backed TLS for both client and server
- **Part 2 — HTTP/2**: Multiplexed streams over TLS, with an in-house frame codec and HPACK (no `nghttp2`; see Part 2)
- **Part 3 — HTTP/3 / QUIC**: UDP-based multiplexed transport via `quiche` or `ngtcp2`
- **Part 4 — Raw UDP**: First-class UDP socket support for custom protocols

Each part builds on the previous. Status (2026-12-14): Part 1 shipped
(`specs/progress/2026-07-31-tls-stdlib.md`), and the server side of TLS was later
rebuilt on memory-BIO sessions driven by the event loop. Part 4 shipped
separately as `stdlib/udp.march` (`specs/progress/2026-11-04-udp-stdlib-high-throughput.md`).
Part 2 is designed below and not started; it also covers Bastion integration
and the HTTP Arena benchmark submission. Part 3 is future work.

---

## Part 1 — TLS Foundation

### Goal

Add TLS support to March's networking layer so HTTPS client connections and
HTTPS server listeners both work. The TLS layer wraps existing TCP file
descriptors returned by `tcp_connect` / `tcp_accept` and exposes an
identical read/write API.

### Design Decisions

- **Backend**: OpenSSL 3.x (available via Homebrew on macOS, system package on
  Linux). BoringSSL is API-compatible; the C file can be compiled against
  either by adjusting the include path.
- **Object model**: TLS contexts (`SSL_CTX *`) and connections (`SSL *`) are
  stored as opaque `int64_t` handles (pointer-cast) on the March side, matching
  how March already treats file descriptors.
- **Blocking I/O**: The initial version uses blocking `SSL_read` / `SSL_write`.
  Non-blocking integration with `kqueue`/`epoll` is a follow-on (Part 2).
- **Certificate verification**: Enabled by default for clients; disabled by
  default for servers (server sends cert, does not request one from client).
- **SNI**: `SSL_set_tlsext_host_name` is called automatically on client connect.
- **ALPN**: Configurable list of protocol names (e.g. `["h2", "http/1.1"]`).
- **Session resumption**: TLS 1.3 session tickets enabled by default; 0-RTT
  is left for Part 2 (requires careful replay protection).
- **Min TLS version**: Defaults to TLS 1.2; configurable to TLS 1.3.

### C API (`runtime/march_tls.c` + `runtime/march_tls.h`)

```c
// Build a server-side SSL_CTX. cert_file/key_file are PEM paths.
// alpn is a March List(String). min_tls_version: 0→TLS1.2, 1→TLS1.3.
// Returns Ok(ctx_handle:i64) or Err(String).
void *march_tls_server_ctx(void *cert_file, void *key_file,
                            void *ca_file, void *alpn_list,
                            int64_t min_tls_version);

// Build a client-side SSL_CTX. ca_file may be NULL (uses system roots).
void *march_tls_client_ctx(void *ca_file, void *alpn_list,
                            int64_t min_tls_version, int64_t verify_peer);

// Perform TLS client handshake on an already-connected TCP fd.
// hostname is used for SNI and certificate verification.
// Returns Ok(ssl_handle:i64) or Err(String).
void *march_tls_connect(int64_t fd, int64_t ctx_handle, void *hostname);

// Perform TLS server handshake on an accepted TCP fd.
// Returns Ok(ssl_handle:i64) or Err(String).
void *march_tls_accept(int64_t fd, int64_t ctx_handle);

// Read up to max_bytes from a TLS connection.
// Returns Ok(String) or Err(String). Ok("") means clean shutdown.
void *march_tls_read(int64_t ssl_handle, int64_t max_bytes);

// Write data to a TLS connection.
// Returns Ok(Int) — bytes written — or Err(String).
void *march_tls_write(int64_t ssl_handle, void *data);

// Perform TLS shutdown and free the SSL object. Does NOT close the fd.
void march_tls_close(int64_t ssl_handle);

// Free an SSL_CTX.
void march_tls_ctx_free(int64_t ctx_handle);
```

### March API (`stdlib/tls.march`)

```
mod Tls do

  -- TlsVersion: minimum TLS protocol version
  type TlsVersion = Tls12 | Tls13

  -- TlsError: all failure modes
  type TlsError =
    TlsHandshakeFailed(String)
    | TlsCertError(String)
    | TlsReadError(String)
    | TlsWriteError(String)
    | TlsContextError(String)

  -- TlsConfig: configuration for a TLS context
  type TlsConfig =
    TlsConfig(
      String,        -- cert_file  (PEM path, "" for client-only ctx)
      String,        -- key_file   (PEM path, "" for client-only ctx)
      String,        -- ca_file    (PEM path, "" → system roots)
      List(String),  -- alpn       (e.g. ["h2", "http/1.1"])
      TlsVersion,    -- min_version
      Bool           -- verify_peer (True for clients, False for servers)
    )

  -- Opaque context and connection handles
  type TlsCtx  = TlsCtx(Int)
  type TlsConn = TlsConn(Int)

  fn client_ctx(config) ...
  fn server_ctx(config) ...
  fn connect(fd, ctx, hostname) ...
  fn accept(fd, ctx) ...
  fn read(conn, max_bytes) ...
  fn write(conn, data) ...
  fn close(conn) ...
  fn ctx_free(ctx) ...

  -- Convenience: full HTTPS GET
  fn https_get(url) ...

end
```

### Tests (`test/stdlib/test_tls.march`)

Unit tests cover:
1. Default `TlsConfig` construction and field access
2. `client_ctx` with system roots returns `Ok(TlsCtx(_))`
3. `tls_version_to_string` helpers
4. `connect` to `example.com:443` returns `Ok(conn)`, reads HTTP response
5. `write` + `read` round-trip over loopback (requires spawning a test server)
6. `close` is idempotent (no crash on double-close guard)
7. `server_ctx` with a self-signed cert returns `Ok(TlsCtx(_))`

### Build integration

`runtime/march_tls.c` is compiled as part of the native March binary. It
requires linking against `-lssl -lcrypto`. The `bin/dune` file (or the Makefile
for the native executable) must add:

```
(c_names march_tls)
(c_library_flags (-lssl -lcrypto))
```

Or equivalently in the Makefile:

```makefile
LDFLAGS += -lssl -lcrypto
```

The OpenSSL headers are found at:
- macOS (Homebrew): `/opt/homebrew/opt/openssl@3/include`
- Linux: `/usr/include/openssl`

### File list

| File | Description |
|------|-------------|
| `specs/plans/http2-http3-udp-plan.md` | This file |
| `runtime/march_tls.h` | C header |
| `runtime/march_tls.c` | OpenSSL 3 implementation |
| `stdlib/tls.march` | March TLS module |
| `test/stdlib/test_tls.march` | Unit tests |

---

## Part 2 — HTTP/2

**Status:** designed 2026-12-14 and revised the same day after an independent
review; not started. The review read the code and Arena's repository but ran
nothing, so every gap below still needs a failing test first. This part has
three tracks that share one schedule ("Sequencing" at the end):

- **2A, the protocol:** HTTP/2 in `HttpServer`, over TLS (`h2`) and cleartext
  with prior knowledge (`h2c`).
- **2B, Bastion:** what the Bastion web framework
  (`github.com/march-language/bastion`, a separate package since it left the
  stdlib) needs before its apps can turn HTTP/2 on.
- **2C, HTTP Arena:** submitting March and Bastion to the
  [HTTP Arena](https://http-arena.com/) benchmark. Arena's test profiles set
  several requirements that 2A would otherwise have left out.

Todos: `specs/todos/2026-12-14-http2-server.md` (2A),
`specs/todos/2026-12-14-http-server-arena-prerequisites.md` (the HTTP/1.1 gaps
in 2C), `specs/todos/2026-12-14-bastion-http2-integration.md` (2B) and
`specs/todos/2026-12-14-http-arena-submission.md` (2C).

This section replaces the earlier two-line sketch, which assumed `nghttp2`.

### What HTTP Arena asks for

Read from the Arena docs (`https://http-arena.com/docs/`) and a clone of
`http-arena/HttpArena` at `e5ffc44` on 2026-12-14. The benchmark changes
often, so re-read the profile pages and scripts before each milestone.

- **How it runs.** Each entry is a directory `frameworks/<name>/` with a
  `Dockerfile` and a `meta.json` in the `http-arena/HttpArena` repo. The
  container runs with `--network host` on a 64-core/128-thread Threadripper,
  pinned to 64 hardware threads (32 on the database profiles); the load
  generators get the rest. Each profile runs three times and the best run
  counts. Most runs last 5 s; `async` and `async-db` run 10 s, `json` 15 s
  after a warm-up, and the latency profiles 20 s.
- **Connection counts vary by profile:** 512 for `8gbit`, 4,096 to 16,384 for
  most HTTP/1.1 profiles, 32,000 for `async`, 64,000 for `uneven-con`, and a
  ramp to 1,000,000 for `connections-1m`.
- **Scoring.** Each board's composite normalises every scored profile to the
  leader. **A scored profile an entry doesn't subscribe to scores zero.** On
  the HTTP/1.1 board that includes `connections-1m` and the two latency
  profiles; on the HTTP/2 board it includes `static-h2`.
- **Ports are fixed.** One container serves all of them at once:

  | Port | Protocol | Profiles |
  |---|---|---|
  | 8080 | HTTP/1.1 cleartext, WebSocket | `baseline`, `limited-conn`, `json`, `json-comp`, `async`, `async-db`, `echo-ws`, the latency and connection profiles |
  | 8081 | HTTP/1.1 over TLS | `json-tls`, `static-tls`, `8gbit` |
  | 8082 | HTTP/2 cleartext, prior knowledge | `baseline-h2c`, `json-h2c` |
  | 8443 | HTTP/2 over TLS, ALPN `h2` (also HTTP/3 and gRPC) | `baseline-h2`, `static-h2` |

  The certificate is mounted at `/certs/server.crt` and `/certs/server.key`.
  Validation checks the certificate's fingerprint and requires TLS 1.3 with an
  AEAD cipher. On 8081 it requires that an HTTP/1.1 client is served HTTP/1.1;
  the docs disagree with each other on whether `h2` may also be offered there,
  so offer only `http/1.1`.
- **HTTP/2 load.** `h2load` (nghttp2 1.69+) with `-t 64 -D 5s`:
  - `baseline-h2`: `GET /baseline2?a=1&b=1`, 256 and 1,024 connections, 100
    concurrent streams each (`-m 100`).
  - `baseline-h2c`: the same request, 256 to 4,096 connections, `-m 100`.
  - `json-h2c`: `GET /json/{count}?m=N` from a URI list, 1,024 and 4,096
    connections, `-m 32`.
  - `static-h2`: 20 files under `/static/`, 256 and 1,024 connections, `-m 32`.
- **Rules.** An entry is a *framework*, an *engine* or *infrastructure*. A
  runtime's built-in HTTP server counts as a framework. Framework entries run
  in `standard` mode (documented APIs, production settings) or `tuned` mode.
  Both forbid pre-computed response bodies, response caching, and hand-rolled
  static-file caches. Compression and static-file serving must come from the
  framework's own middleware or handler, not from code written in the entry.
  Standard mode also forbids custom TCP and thread tuning in the entry, so
  every fix below has to be the server's default behaviour.
- **Validation.** `scripts/validate.sh <name>` must pass before any benchmark
  run. It sends random parameters, requests split at every byte offset, chunked
  request bodies, and random binary bodies that must be echoed exactly.
- **Chunked bodies are on the hot path.** The `baseline` and `limited-conn`
  load itself rotates GET, POST with `Content-Length`, and chunked POST
  (`scripts/lib/tools/gcannon.sh`).
- **`tls_check` and `resilience` are `meta.json` flags, not profiles.**
  `tls_check` needs one more TLS listener, on port 9000.
- **Tiers.** The maintainers assign `flagship`, `emerging` or `experimental`.
  New languages have entered as `experimental`, which is hidden on the
  leaderboard by default.

What this changes in the design:

1. **h2c with prior knowledge is in scope.** Two of the four HTTP/2 profiles
   use it. An earlier draft of this section left h2c out.
2. **One process must serve four ports with different protocols.** Today the
   server has one main port and one extra cleartext listener, which is enough
   for 8080 plus 8081 but not for 8082 and 8443 as well.
3. **`SETTINGS_MAX_CONCURRENT_STREAMS` must be at least 100.**
4. **Throughput at 100,000 concurrent streams matters**, so the batch fast
   path the HTTP/1.1 server has must carry over to HTTP/2.
5. **Several HTTP/1.1 gaps block an entry before HTTP/2 does** (2C).

---

### 2A — The protocol

#### Goal

`HttpServer` serves HTTP/2 with no change to handler code: a handler that is
`Conn -> Conn` today serves an HTTP/2 request as it is. Both transports are
supported: `h2` over TLS chosen by ALPN, and `h2c` with prior knowledge on a
cleartext listener. The client (`stdlib/http_transport.march`) comes after the
server and reuses the same codec.

**Not in the first version:**

- **The `Upgrade: h2c` handshake.** RFC 9113 removed it. Prior knowledge is the
  only cleartext mode.
- **Server push.** Browsers have removed it. The server never sends
  `PUSH_PROMISE`.
- **Stream priorities.** RFC 9113 deprecated the RFC 7540 priority tree.
  `PRIORITY` frames are parsed and ignored. RFC 9218 priorities can come later.
- **WebSockets over HTTP/2** (RFC 8441). We don't advertise
  `SETTINGS_ENABLE_CONNECT_PROTOCOL`, so a browser that wants a WebSocket opens
  a separate HTTP/1.1 connection, which the server already handles.
- **Streaming bodies.** A request body is buffered whole and a response body is
  a whole `String`, exactly as on HTTP/1.1.
- **Trailers and gRPC.** gRPC needs response trailers and a protobuf library.
  The frame writer keeps "headers, data, optional trailing headers" as its
  shape so trailers can be added without a redesign.

#### Where the server is today

Everything below was read from the code on 2026-12-14. Re-check it before
starting, because this area changes often.

- **The wire layer is C.** `runtime/march_http_evloop.c` runs one kqueue/epoll
  loop per core. The HTTP/1.1 parser is C (`runtime/march_http_parse_simd.c`,
  `runtime/march_http_io.c`), and `make_conn` in `runtime/march_http.c` builds
  the March `Conn`. Handlers never touch bytes on the wire.
- **Handlers run as a batch.** The loop parses up to `EVLOOP_PIPELINE_BATCH`
  (32) pipelined requests and runs their handlers as one green thread hosted by
  the loop (`evloop_job_t`). A handler that parks moves to a scheduler thread.
  **Only one batch per connection is in flight, and responses go out in request
  order.** HTTP/2 breaks that assumption. Three more details of today's batch
  don't survive HTTP/2 either:
  - A batch that stops early leaves its unrun requests in the read buffer, and
    they are parsed again later (`evloop_settle_job`).
  - A handler that fails (a `NULL` result) gets a 500 and the whole connection
    is closed.
  - A connection with a batch in flight is untimed.
- **Server TLS is already non-blocking.** `runtime/march_tls_session.c` runs
  each session on memory BIOs, and the loop drives it through
  `g_march_tls_ops` (`runtime/march_tls_ops.h`), so OpenSSL is linked only into
  programs that use TLS.
- **Server ALPN is fixed to HTTP/1.1.** `k_alpn_http11` and
  `alpn_select_http11` in `runtime/march_tls_server.c` select `http/1.1` or
  nothing.
- **Listener configuration is one global.** `g_march_https`
  (`runtime/march_https.c`) holds one TLS setting, one certificate slot and one
  optional cleartext port (`HttpServer.plain_listener`). `HttpServer.listen`
  blocks, so a program cannot simply start a second server.
- **`Conn` is 13 positional fields**, built by `make_conn`. It has no scheme,
  host or protocol field: `HttpServer.scheme` looks the connection up by fd in
  the TLS registry, and the host is the `host` request header. Code outside
  the stdlib matches `Conn` positionally (Bastion's `lib/testing/test_conn.march`),
  so **this plan adds no field to `Conn`.**
- **`HttpServer.fd(conn)` identifies a connection, not a request.** It is
  marked `@[stdlib_internal]`, and code outside the stdlib that calls it no
  longer compiles (2B, item B1).
- **Other server paths exist.** The thread-pool server (`MARCH_HTTP_EVLOOP=0`),
  `spawn_n`, and the interpreter's own development server, which decodes
  chunked bodies but refuses TLS and `plain_listener`.
- **Request size is capped.** `HttpServer.max_request_bytes` (default 32 MiB)
  bounds one request's headers plus body. HTTP/2 uses the same limit.

#### Decision: write our own codec, not `nghttp2`

HTTP/2 framing is a 9-byte header and ten frame types. HPACK (RFC 7541) is a
61-entry static table, a size-bounded dynamic table, integer and string coding,
and a fixed Huffman code. That comes to roughly 1–2k lines of C with no deep
algorithms. By comparison, TLS justifies a library (OpenSSL); HTTP/2 framing
does not.

- **nghttp2's callback model fits badly.** Every header, data chunk and stream
  close would be a C callback into state we own. The loop already owns
  connection state, buffers and deadlines on its native stack. A codec we write
  can be a plain "feed bytes, get events" function that the loop calls.
- **No new system dependency.** nghttp2 would mean packaging on macOS and Linux,
  CI images, and the runtime link lists that `scripts/check-runtime-sources.sh`
  polices.
- **It matches the rest of the server.** The HTTP/1.1 parser, the response
  writer and WebSocket framing are all in-house.
- **The fast path needs to be ours.** The decode-side header cache below
  depends on owning the HPACK dynamic table.
- **Correctness can be measured.** `h2spec` is an external conformance suite of
  about 150 cases, and Arena's validator and resilience suite add more.

The cost is security hardening. nghttp2 has already been patched for a run of
HTTP/2 denial-of-service attacks, and we would start without those fixes. The
limits under "Security limits" are therefore **required for the first
release**.

#### Decision: the codec lives in C, in the runtime

The HTTP/1.1 parser, TLS and WebSocket framing are all C on the loop's native
stack, and March code only ever sees a `Conn`. A codec in March would run
protocol state on green threads and cross the C/March boundary on every frame.
So the codec is C.

It is pure C with no external library, so it is **always linked** and does not
go through `g_march_tls_ops`. h2c needs it in programs that never link OpenSSL.

#### Architecture

```
socket ─► [TLS session, ALPN = h2]  or  [cleartext, preface sniffed]
            │ plaintext bytes
            ▼
         h2 connection (C): preface, SETTINGS, frame decode, HPACK decode,
            │                stream table, flow-control windows, limits
            │ decoded requests → the connection's ready queue
            ▼
         make_conn (pseudo-headers → method, path, `host` header) ─► jobs of
            │                              up to 32, one hosted green thread each
            │ response Conns
            ▼
         h2 connection: HPACK encode → HEADERS + DATA frames, coalesced into
            │            one write
            ▼
         [TLS session] ─► socket
```

New runtime files, each added to `runtime/sources.list` with a role:

| File | Contents |
|---|---|
| `runtime/march_h2_frame.{c,h}` | Parse and serialize all ten frame types; frame-size and stream-id rules |
| `runtime/march_hpack.{c,h}` | Static table, dynamic table with eviction, integer and string coding, Huffman encode/decode |
| `runtime/march_hpack_tables.h` | The RFC 7541 Appendix A static table and Appendix B Huffman code, generated from the RFC text by `scripts/gen-hpack-tables.py` (which checks the text's sha256 and that the code is canonical) |
| `runtime/march_h2_conn.{c,h}` | Connection state: preface check, SETTINGS exchange and ACK, stream table and state machine, connection and stream windows, `GOAWAY`, `PING`, `RST_STREAM`, the limits |

The codec does no I/O. It consumes plaintext bytes and returns events (request
ready, stream reset, connection error), then produces bytes for the loop to
send. That keeps it testable in isolation.

**Landed (step 2, codec only):** `march_hpack.{c,h}`, `march_hpack_tables.h`
and `march_h2_frame.{c,h}`, with `test/test_h2_codec.c` (dune rule
`test_h2_codec_runner`). They are `unit-test-only` in `runtime/sources.list`
until `march_h2_conn.c` uses them, so no program links them yet. What the
codec settles, for the connection layer to rely on:

- `march_hpack_decode` takes one complete header block. Over the header-list
  limits it stops emitting fields but keeps decoding and inserting, and returns
  `MARCH_HPACK_OVER_LIMIT`: the table stays in step, so the stream gets `431`
  and the connection lives. Any other failure is `COMPRESSION_ERROR`.
- Integers past 2^31 - 1, or padded with zero continuation groups, are refused.
  A size update is accepted only before the first field and only up to our
  setting; lowering the setting makes the next block's opening update mandatory.
- The encoder sends a pending size update (smallest, then final) at the start of
  the next block, does not index values over 512 bytes, honours never-indexed,
  and uses Huffman when it is no longer than the plain string (as the RFC's own
  examples do).
- `march_h2_parse_frame` checks one frame on its own and classes each failure as
  a stream or connection error with the RFC 9113 code; the stream state machine,
  CONTINUATION sequencing and windows are `march_h2_conn.c`'s.

#### Listeners (new, and a prerequisite)

The single global becomes a list of listeners. Each has a port, a transport
(TLS or cleartext), the protocols it accepts, and optionally its own plugs.
The certificate slot stays global: every TLS listener serves the same
certificate, and `reload_tls` keeps working.

```march
Authority.must(HttpServer.new(8443)                                   -- main listener
  |> HttpServer.tls(HttpServer.TlsFiles(cert, key))                   -- ...is TLS, as today
  |> HttpServer.http2()                                               -- ...and offers h2, then http/1.1
  |> HttpServer.plug(app)
  |> HttpServer.listener(8080, [HttpServer.Http1])                    -- cleartext HTTP/1.1
  |> HttpServer.listener(8081, [HttpServer.Tls, HttpServer.Http1])    -- TLS, http/1.1 only
  |> HttpServer.listener(8082, [HttpServer.Http2])                    -- h2c, prior knowledge
  |> HttpServer.listen())
```

The names are a sketch; settle them in the first PR. Rules:

- **`tls` keeps its meaning:** it makes the main listener TLS and installs the
  certificate. Nothing that works today changes.
- **An extra listener is cleartext unless its list has `Tls`.** Its plugs
  default to the server's; `plain_listener` keeps working as a wrapper that
  passes its own.
- **ALPN follows the listener's protocol list**, in order. `[Http2, Http1]`
  prefers `h2` and falls back to `http/1.1`. `[Http1]` offers only `http/1.1`.
  The `SSL_CTX` and its ALPN callback are shared by every listener
  (`runtime/march_tls_server.c`), so each TLS session carries its listener's
  list and the callback reads it from the session.
- **A TLS listener with only `Http2`** fails the handshake with
  `no_application_protocol` when the client doesn't offer `h2`. Today's
  callback returns "no ALPN" and serves HTTP/1.1, which would be wrong there.
- **`h2` needs adequate TLS.** Negotiate it only on TLS 1.3, or TLS 1.2 with an
  ECDHE AEAD suite; set the cipher list so the suites RFC 9113 Appendix A
  forbids can't be chosen.
- **A cleartext listener that accepts both** compares the first bytes of a
  connection with the 24-byte preface `PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n` *as
  they arrive*. The first byte that differs makes it HTTP/1.1 at once; all 24
  matching makes it HTTP/2. It must not wait for 24 bytes: `GET / HTTP/1.1`
  plus a blank line is only 18. A cleartext listener with only `Http2` closes
  on a mismatch.
- **`HttpServer.http2(server)`** is the short form for "the main listener also
  offers `h2`": `HttpServer.protocols(server, [Http2, Http1])`. (Built
  2026-12-20 without the startup panic this sketch had for a cleartext main
  listener: there it means h2c with prior knowledge beside HTTP/1.1, which is
  harmless for browsers and what an h2c benchmark needs.) `listen` refuses an
  empty `protocols` list.
- **Bootstrap mode** (`tls_wait_for_cert`) applies to every TLS listener alike.
- Every loop thread owns one `SO_REUSEPORT` socket per listener.
- Each extra port is checked against `IO.NetListen`, as `plain_listener` is.
- **Where it works.** HTTP/2 and extra listeners exist only in the event-loop
  server. The thread-pool server and the interpreter's development server
  refuse to start, with a message, when a server asks for an HTTP/2 listener or
  more listeners than they support, the way the interpreter refuses TLS today.
  `spawn_n` follows whichever server it runs. The builtins behind the new
  functions need their typecheck, codegen and interpreter entries (the
  `compiler-builtin` skill lists the sites).

#### Event-loop changes (`runtime/march_http_evloop.c`)

1. **Choosing the protocol.** For TLS, the loop reads the ALPN result through a
   new `alpn` entry in `march_tls_ops_t` (wrapping `SSL_get0_alpn_selected`).
   For cleartext, it sniffs the preface. `conn_state_t` gains a protocol tag
   and a pointer to the h2 state.
2. **Many requests in flight on one connection.** This is the largest change.
   - **A ready queue per connection.** HPACK is stateful, so a request is
     decoded exactly once. Decoded requests go into the connection's ready
     queue, each with its stream id. Nothing is ever parsed again from the read
     buffer, unlike HTTP/1.1.
   - **Jobs of up to 32.** The loop takes requests from the queue in jobs of at
     most `EVLOOP_PIPELINE_BATCH`, each run as one hosted green thread, the way
     pipelined HTTP/1.1 requests are. A job that never parks is handled and
     answered without leaving the loop thread. 100 requests from one read are
     four jobs, run back to back. The write batch (512 iovecs today) is sized
     for a job, not for a read.
   - **A parked handler doesn't hold up the rest.** Handlers in a job run one
     after another. When the loop sees that a job has parked, it takes the
     job's requests that haven't started and puts them back at the front of the
     ready queue, to run as a new job. Each request has a claim flag that the
     job's green thread and the loop set with a compare-and-swap, so a request
     runs exactly once even after the parked green thread has moved to a
     scheduler thread.
   - **Limits.** Up to `SETTINGS_MAX_CONCURRENT_STREAMS` streams are open at
     once; the number of jobs in flight is bounded by that.
   - **Responses** are written as soon as their job is done, each on its own
     stream, regardless of order.
   - **A failed handler fails its stream, not the connection.** If no response
     headers have been sent it gets a `500`; otherwise `RST_STREAM
     INTERNAL_ERROR`. Other streams carry on.
   - **Reading never stops for a running job.** The `busy` flag and the
     `read_pending`/`close_pending` bookkeeping become per-job. The connection
     keeps reading, because a `WINDOW_UPDATE`, a reset or a new request can
     arrive at any time. Reading stops only for back-pressure (item 8).
   - A job that finished on a scheduler thread hands its results back through
     the existing done list (`evloop_finish_job`), each with its stream id.
3. **Writing a response.** The response `Conn` becomes:
   - a `HEADERS` frame with `:status` and HPACK-encoded headers. Header names
     are **lowercased** (handlers set mixed-case names, and curl and h2load
     treat an uppercase name as a stream error). Connection-specific headers
     are removed (`connection`, `keep-alive`, `transfer-encoding`, `upgrade`,
     `proxy-connection`). A name or value containing CR, LF or NUL fails the
     stream with a `500` and is logged;
   - `DATA` frames, split at the peer's `SETTINGS_MAX_FRAME_SIZE` and limited
     by the stream and connection windows. Data that doesn't fit is queued on
     the stream until a `WINDOW_UPDATE` arrives. A `HEAD` request and a `204`
     or `304` response send no `DATA`.

   All frames from one job go out in one write (one TLS record run, or one
   `writev`).
4. **Building the request.** `Conn` keeps its shape, so:
   - `:method` and `:path` fill the method, path and query fields.
   - `:authority` becomes the `host` request header. If the request also has a
     `host` header and the two differ, it is refused with `400`.
   - `:scheme` is checked to be `http` or `https` and then dropped.
     `HttpServer.scheme` keeps answering from the connection's transport.
   - Validation follows RFC 9113 §8.2 and §8.3. Any of these is a stream error
     (`PROTOCOL_ERROR`): a pseudo-header after a regular header, repeated,
     missing or unknown; an uppercase or otherwise illegal byte in a name; CR,
     LF or NUL in a value, or leading or trailing whitespace; a
     connection-specific header; `te` with any value but `trailers`; a `:path`
     that is empty or doesn't start with `/` (except `*` for `OPTIONS`); the
     `CONNECT` method.
   - Split `cookie` headers are joined with `"; "`.
   - A `content-length` that doesn't match the `DATA` received is a stream
     error. Request trailers are decoded (HPACK must stay in sync) and
     discarded.

   These checks exist because `Conn` is HTTP/1.1-shaped: a header value with a
   line break in it that reached a handler, a log or a proxied request would be
   a request-smuggling hole.
5. **Protocol and request identity.**
   - (Done. Not named `protocol`, which is a March keyword.)
     `HttpServer.http_version(conn)` looks the connection up by fd, as `scheme`
     does. It returns `"HTTP/1.1"` for a conn with no live socket and under the
     interpreter.
   - **No request id is added to `Conn`.** Inside the runtime a job pairs each
     request with its stream id by position. Code that needs a per-request key
     must put its own token in the conn's assigns; the fd is not one (2B, B1).
6. **WebSocket upgrades.** A handler that returns a WebSocket upgrade on an
   HTTP/2 request gets a `500` on that stream and a logged error. This can't
   happen with a conforming client, because `Upgrade` is forbidden on HTTP/2.
7. **Stopping.** A stopping server sends `GOAWAY` with the last stream id it
   accepted, lets in-flight streams finish, then closes. A client that reaches
   stream id 2³¹−1 gets a `GOAWAY` and must reconnect.
8. **Memory and back-pressure.** Bodies are buffered whole, so without a budget
   one connection could hold `max_request_bytes` × 128 streams, about 4 GiB.
   - **Request bodies.** A connection may hold at most `max_request_bytes` of
     request bodies at once, counting bodies still arriving and bodies whose
     handlers haven't finished. That is the same bound an HTTP/1.1 connection
     has. The connection-level receive window *is* this budget: it starts at
     the budget (raised from the default 65,535 by a `WINDOW_UPDATE` on stream
     0, since `SETTINGS` can't set it) and is replenished only when a
     request's `Conn` is released. Stream windows start at 1 MiB and are
     replenished as data arrives.
   - **Responses.** Queued output per connection is capped (4 MiB by default,
     configurable). Above the cap the loop stops reading from that connection
     and stops starting its jobs until the queue drains.
   - A peer that changes `SETTINGS_INITIAL_WINDOW_SIZE` mid-connection adjusts
     every open stream's send window, which may go negative (RFC 9113 §6.9.2).
9. **Timeouts.** An HTTP/2 connection nearly always has work in flight, so it
   can't be "untimed while busy" as HTTP/1.1 is. It gets its own timers, set
   from the existing options:
   - **Preface and first `SETTINGS`:** the header timeout.
   - **A header block in progress** (`HEADERS` without `END_HEADERS`): the
     header timeout, per stream.
   - **A request body in progress:** the progress timeout, per stream; expiry
     resets the stream.
   - **Send progress:** if queued output hasn't shrunk for the progress
     timeout, the connection is closed. This is what catches a peer that
     holds the window at zero or never reads.
   - **Idle:** the idle timeout runs only while no stream is open, and only
     opening a stream resets it. `PING` and `WINDOW_UPDATE` frames do not.
   - We answer the client's `PING`; we don't send our own.

#### Performance design

Arena's `baseline-h2` opens up to 1,024 connections with 100 streams each. The
handler is trivial, so the protocol layer is the cost.

- **Batching** (above) is the main lever: one read, then one green-thread
  switch and one write per 32 requests.
- **Decode-side header cache.** `h2load`, browsers and proxies send the same
  headers on every request, so after the first request each header is a
  one-byte index into the HPACK dynamic table. Each dynamic-table entry keeps
  the March strings for its name and value, built once and shared by reference
  count. A fully indexed request then allocates no header strings (the list
  cells and header tuples are still allocated per request). This caches
  decoded *request* headers only. It is not response caching, which Arena
  forbids. Reference counts are already atomic on loop and scheduler threads.
  The risk is a leak when a connection closes with jobs outstanding, so the
  table's strings are released when the last job finishes, not when the socket
  closes. **This lands last and only if profiling shows header allocation
  matters.**
- **Encode side.** Use the static table for `:status` and common names, and the
  dynamic table for values that repeat (`content-type`, `server`, and `date`
  until the second changes). A typical response header block is then a few
  bytes. Huffman-encode a literal only when it comes out shorter.
- **Flow control.** Windows are as in "Memory and back-pressure". Send a
  stream `WINDOW_UPDATE` when half a window has been consumed, not per frame.
- **Settings.** `SETTINGS_MAX_CONCURRENT_STREAMS` defaults to 128 (Arena needs
  100), and is configurable.
- **TLS.** Fill records up to 16 KiB before flushing.

Before tuning any of this, profile on Linux with `perf`. A guess about where
the time goes is not a reason to change the design.

#### What handlers see

- `HttpServer.http_version(conn)` returns `"HTTP/1.1"` or `"HTTP/2"`.
- `HttpServer.scheme(conn)` and `HttpServer.peer_addr(conn)` work unchanged.
- The host arrives as the `host` request header on both protocols.
- `Conn` itself is unchanged, so `test_conn` and code that matches `Conn`
  positionally keep working.
- HTTP/2 is **off by default** and turned on per listener. It becomes the
  default for TLS listeners after it has run in production for a while (the
  forgepm.org server is the obvious first user), the same way the event-loop
  server became the default (PR #150).

#### Security limits (required for the first release)

Each limit gets a test that sends the attack and checks for the expected
`GOAWAY` or `RST_STREAM` and for bounded memory use. Arena's opt-in resilience
suite sends some of the same attacks, including the CONTINUATION flood, at a
container capped at 4 GiB and 2 CPUs.

| Threat | Limit and response |
|---|---|
| HPACK decompression bomb; zero-length headers (CVE-2019-9516) | Advertise `SETTINGS_HEADER_TABLE_SIZE` 4096. Cap the decoded header list at 64 headers (what HTTP/1.1 accepts, `MARCH_HTTP_MAX_HEADERS`) and 64 KiB, counting each header as name + value + 32 bytes (RFC 7541 §4.1), as it is decoded. **Over the cap, keep decoding the block to its end**, applying dynamic-table inserts but building no strings, so HPACK stays in sync; then answer `431` on that stream. A block that also passes the CONTINUATION cap is a connection error. |
| CONTINUATION flood (2024, CVE-2024-27316 family) | Cap total header-block bytes and the number of `CONTINUATION` frames per block. Over the cap: `GOAWAY ENHANCE_YOUR_CALM` and close, without buffering the rest. |
| Rapid Reset (CVE-2023-44487) and MadeYouReset (CVE-2025-8671) | A stream's slot stays occupied until its handler finishes, **whoever reset it**: the client, or the server in response to a malformed frame the client sent on purpose. Count both kinds of reset per connection over a sliding window; over the limit: `GOAWAY ENHANCE_YOUR_CALM`. A reset stream's result is dropped. |
| Too many streams | Answer a stream over `SETTINGS_MAX_CONCURRENT_STREAMS` with `RST_STREAM REFUSED_STREAM`. |
| Control-frame reply floods: `SETTINGS`, `PING` (CVE-2019-9512/9515), resets we are provoked into sending (CVE-2019-9514) | One cap on all queued control frames: `SETTINGS` and `PING` acks and `RST_STREAM`. A client that won't read them is closed. |
| `PRIORITY` flood (CVE-2019-9513) | `PRIORITY` frames are checked (length 5; a stream depending on itself is a stream error, which h2spec tests) and otherwise ignored. Count them; over the limit: `GOAWAY ENHANCE_YOUR_CALM`. |
| Empty-frame flood (CVE-2019-9518) | Count zero-length `DATA` and `HEADERS` frames without `END_STREAM`. Over the limit: `GOAWAY ENHANCE_YOUR_CALM`. |
| Data Dribble (CVE-2019-9511) and slow readers (CVE-2019-9517) | The output cap and the send-progress deadline in "Memory and back-pressure" and "Timeouts". Count `WINDOW_UPDATE`s with tiny increments; over the limit: `GOAWAY ENHANCE_YOUR_CALM`. |
| Memory held by request bodies | The per-connection body budget in "Memory and back-pressure". |
| Window arithmetic | A window above 2³¹−1 is a `FLOW_CONTROL_ERROR`; a zero increment is a `PROTOCOL_ERROR`. |
| HPACK parsing | An integer that would overflow; a Huffman string with more than 7 padding bits, padding that isn't all ones, or an EOS symbol; a dynamic-table size update above the advertised limit or after the first header: `COMPRESSION_ERROR`. |
| Header smuggling into the HTTP/1.1-shaped `Conn` | The request validation in "Building the request". |
| Request size | `max_request_bytes` applies to one request's headers plus `DATA`, exactly as on HTTP/1.1. |
| Weak TLS under `h2` | `h2` is not agreed in ALPN on a prohibited cipher: the client gets HTTP/1.1, or a refused handshake on an HTTP/2-only listener (built this way 2026-12-21 instead of `INADEQUATE_SECURITY` after the fact). |
| h2c preface sniffing | A connection that stalls partway through the preface is closed by the header timeout, like a stalled HTTP/1.1 request line. |

#### Tests

- **Codec unit tests** in C, next to `test/test_http_simd.c` and
  `test/test_http_io.c`: the RFC 7541 Appendix C HPACK examples, the
  `hpack-test-case` corpus, round trips for every frame type, and the
  malformed-input cases from the table above.
- **A fuzz target** for the frame parser and HPACK decoder (libFuzzer under
  ASAN), run for a fixed budget in the nightly Linux job. Apple's clang ships
  no libFuzzer.
- **h2spec** against a running server, over both TLS and h2c: every section of
  the `generic`, `http2` and `hpack` suites must pass, in a Linux CI job. h2spec
  follows RFC 7540, so it expects the `PRIORITY` errors listed above.
- **End-to-end** cases alongside `test/test_https_native.ml`, using
  `curl --http2` and `curl --http2-prior-knowledge`: a GET, a POST with a body,
  100 concurrent streams on one connection, a response larger than the initial
  window (exercises flow control), a handler that parks while others on the
  same connection finish, the same listener serving HTTP/1.1 and HTTP/2
  clients, and four listeners in one process.
- **Flood tests** for each row of the security table, each asserting bounded
  memory as well as the right error.
- **Smuggling cases:** every rejection in "Building the request", and the
  HTTP/1.1 ones in P1.
- **An ALPN matrix:** for each listener kind, a client offering `h2` only,
  `http/1.1` only, both, and nothing.
- **Operations:** `reload_tls` while HTTP/2 connections are open; stopping the
  server with parked jobs; a handler that fails while other streams on its
  connection are in flight.
- **No HTTP/1.1 regression:** the HTTP/1.1 benchmark before and after preface
  sniffing is added to cleartext listeners.
- **ASAN and RC tracing** over the end-to-end cases. ASAN needs Docker
  locally. The shared header strings in the decode-side cache are the new
  reference-counting risk and get their own leak test.

#### Benchmarks

`h2load` with Arena's flags, against the same routes over HTTP/1.1, on a Linux
machine. Requests per second on the macOS development machines is capped by the
loopback stack; use CPU-microseconds per request there. A new `bench/*.march`
must be registered in `test/test_bench_gate.ml`.

---

### 2B — Bastion integration

Bastion is a separate package (`github.com/march-language/bastion`, 0.5.0,
built on March 0.8.0, depends on Depot 0.4.0). It sits entirely on
`HttpServer`: `Bastion.Server` (`lib/http/bastion_server.march`) builds a plug
from a router and calls `HttpServer.listen` or `spawn_n`. Because the protocol
is chosen below `Conn`, most of Bastion needs no change. The exceptions, found
by reading Bastion's `lib/` on 2026-12-14:

| # | Item | Where | Why |
|---|---|---|---|
| B1 | **Depot middleware keys its tables by `HttpServer.fd(conn)`.** Key them by a token the middleware puts in the conn's assigns, and remove the entries at check-in. | `lib/middleware/depot_middleware.march` | **Blocker, and not only for HTTP/2.** See below. |
| B2 | **Server options.** `Bastion.Opts` is `Opts(port, max_connections, idle_timeout)`. Add TLS and listener settings, and an `http2` switch. | `lib/bastion.march`, `lib/http/bastion_server.march` | Bastion apps have no way to pass TLS or protocol settings through `Bastion.Server.start` today. |
| B3 | **WebSockets stay on HTTP/1.1.** Channels, islands and dev live-reload all call `WebSocket.upgrade`. Add an end-to-end test with a real browser: page over HTTP/2, socket over a second HTTP/1.1 connection. | `lib/channels/channel_server.march`, `lib/islands/island_socket.march`, `lib/runtime/dev.march`, `e2e/` | Needs no code change if the listener offers both protocols. A Bastion app must never configure an HTTP/2-only TLS listener, so B2's API should make "both" the only TLS choice. |
| B4 | **Compression middleware.** Bastion has none. Use the new stdlib plug (2C, P4) and add it to the generated app pipeline. | `lib/middleware/`, `lib/forge/scaffold.march` | Needed for Arena's `json-comp`, and something a production framework should have. |
| B5 | **Static files.** `Bastion.Static` reads the whole file on each request and has ETag support. Add: serving `.br`/`.gz` siblings when the client accepts them, and `Vary: Accept-Encoding`. | `lib/assets/static.march` | Arena's static profiles send `Accept-Encoding: br;q=1, gzip;q=0.8` and ship pre-compressed siblings for the text files. Reading from disk each time already satisfies Arena's "must follow the disk" rule. |
| B6 | **Header hygiene.** Check that no middleware sets `Connection`, `Keep-Alive` or `Transfer-Encoding`, and that the island socket's origin check still finds `host` on HTTP/2. | `lib/security/security_headers.march`, `lib/http/response.march`, `lib/islands/island_socket.march` | The server strips the first three on HTTP/2 anyway; this keeps Bastion's own tests honest. |
| B7 | **Rate limiting.** No change: it keys on `peer_addr`, which is per client either way. Document that one HTTP/2 connection can carry 100+ concurrent requests, so limits should be sized per request, not per connection. | `lib/security/rate_limit.march` | |
| B8 | **`Bastion.Conn.http_version`** (over `HttpServer.http_version`, done; `protocol` is a March keyword) and a protocol field in the request log and telemetry. | `lib/http/conn.march`, `lib/observability/` | Operators need to see which protocol a request used. |
| B9 | **Docs.** Deployment guide: turning HTTP/2 on, and that asset bundling matters less with multiplexing. | `docs/` | |

**B1 in detail.** The middleware stores the request's pool and its checked-out
database connection in Vault tables keyed by the socket's fd.

- **It no longer compiles.** `HttpServer.fd` is `@[stdlib_internal]`, and a
  user file calling it is rejected by March 0.9.0. Bastion 0.5.0 builds on
  March 0.8.0; the review did not build Bastion on 0.9.0, so confirm this
  first. If it holds, B1 blocks Bastion's next March upgrade whatever happens
  with HTTP/2.
- **On HTTP/2 it would be a data bug.** Concurrent streams share one fd, so
  two requests would overwrite each other's entry: one could run its queries
  on the other's connection, or check the same connection in twice.
- **On HTTP/1.1 it is safe for concurrency** (one batch per connection, its
  handlers run in turn, and check-in happens inside the plug) but has two
  smaller faults: a handler that dies before check-in leaves a stale entry the
  next connection on that fd can read, and every `test_conn` shares the key −1.
- **The fix is in Bastion alone.** `with_pool` generates a token, puts it in
  the conn's assigns, and keys both tables by it. Check-in must remove both
  entries: a Vault keyed by a per-request value grows without bound otherwise,
  and Bastion has already had an outage from exactly that (see the note in
  `lib/security/rate_limit.march`). Don't reuse the `"request_id"` assign,
  which `Middleware.request_id` copies from the client's `x-request-id`
  header and so isn't unique.

What needs no change: the router, controllers, sessions, CSRF, CSP, CORS,
uploads (bodies stay buffered), `test_conn` and Bastion's own positional
`Conn` matches (`Conn` keeps its shape), and the dev server (cleartext
HTTP/1.1; browsers only speak HTTP/2 over TLS). The review found no other code
in Bastion that keys on the fd or writes to the socket, outside the WebSocket
paths.

**Compatibility.** HTTP/2 is off by default, so a Bastion release built on the
March version that ships 2A behaves exactly as before. B1 depends on nothing
in this plan and should ship now. B2–B9 follow the March release that has
HTTP/2.

**Bastion's own test additions:** the Depot middleware under 100 concurrent
streams on one connection (each request must see its own database connection,
and the Vault tables must be empty afterwards), the browser WebSocket test
(B3), and Bastion's existing end-to-end suite run a second time over HTTP/2.

---

### 2C — HTTP Arena submission

#### Entries

Two entries, submitted in this order:

1. **`march`**: the stdlib `HttpServer` with no framework. Arena's rules class
   a runtime's built-in server as a *framework* entry. `mode: standard`.
2. **`bastion`**: a Bastion app with Depot. It adds the database profiles and
   shows what a March web app costs over the bare server. `mode: standard`.

Both will most likely be tiered `experimental` at first. forgepm.org running on
March in production is the argument for `emerging`; make it in the PR
description and leave the decision to the maintainers.

Everything an entry uses must be in a **released** March or Bastion, and must
be the default behaviour: Arena's rules require documented APIs and the
framework's own middleware, and standard mode forbids tuning in the entry. So
nothing may be implemented inside the entry directory beyond the endpoint
handlers, and each submission below waits for a release.

#### Server gaps that block an entry

**Status on 2026-12-19:** P1, P3 and P11 landed on main independently of this
plan, and P6 with the codec work (rows marked **Done**). P7 is covered by the
`bastion-httparena` entry, whose run of Arena's own validator (which splits
requests at every offset) passes; that entry, and the rest of the HTTP/1.1
submission, is being done in a separate session.

These are HTTP/1.1 or general server work, independent of HTTP/2. "Confirmed
by reading" means an independent review found the same thing in the code;
nothing here has been reproduced by running the server yet, and each needs a
failing test first.

| # | Gap | Evidence | Blocks |
|---|---|---|---|
| P1 | **Done.** `9c919ff29` decodes chunked request bodies and refuses ambiguous framing (`test/test_http1_rfc9112.ml`). Original text: **Chunked request bodies.** Only `Content-Length` frames a request in the compiled server, so a chunked body's bytes are parsed as the next pipelined request. That is a request desync, not only a missing feature. The fix must also settle the smuggling rules: a request with both `Transfer-Encoding` and `Content-Length`, or with two different `Content-Length`s, is refused with `400` and the connection closed. The interpreter's server already decodes chunked bodies. | Confirmed by reading: `runtime/march_http_parse_simd.c` | `baseline` and `limited-conn` (the load itself sends chunked POSTs), `8gbit` validation |
| P2 | **Four listeners in one process.** Ports 8080 and 8081 work today with `tls` plus `plain_listener`. | "Listeners" in 2A | Phase B onwards (8082 and 8443); `tls_check` (9000) |
| P3 | **Done.** `7ec0799dc` sizes the loops with `march_sched_usable_cpus()`. Original text: **Loop-thread count ignores CPU pinning.** `march_evloop_server_listen` uses `sysconf(_SC_NPROCESSORS_ONLN)`; the scheduler already uses `sched_getaffinity` (`runtime/march_scheduler.c`). With glibc that is 128 loop threads on Arena's 64 pinned CPUs. | Confirmed by reading | Performance on every profile; also wrong in any container with a CPU limit |
| P4 | **Done.** `HttpCompress.wrap` / `response` (`stdlib/http_compress.march`): zstd, brotli or gzip, `Vary`, a weak ETag on a compressed copy. Original text: **A compression plug in the stdlib.** `Compress.accept_encoding` and `Compress.best_encoding` already negotiate; what's missing is the plug that applies the result to a response and sets `Content-Encoding` and `Vary`. | `stdlib/compress.march` | `json-comp`. Its score rewards smaller bodies quadratically, so brotli matters. |
| P5 | **Done** in the stdlib: `HttpStatic.serve` / `serve_with_prefix` / `serve_indexed` (`stdlib/http_static.march`), from Bastion's `Static`, with a stat-based ETag, `304` without reading the file, and `.br`/`.gz` siblings. Bastion wrapping it is B5. Original text: **A static-file plug in the stdlib**, with content types, ETag and conditional GET, and `.br`/`.gz` sibling support. **Decision: move Bastion's `Static` down into the stdlib** and have Bastion wrap it, because `static-h2` is a scored HTTP/2 profile and an entry without it scores zero there. | No static handler in `stdlib/` | `static-h2`, `static-tls` |
| P6 | **Done.** Both listeners pass `MARCH_HTTP_LISTEN_BACKLOG` (65535; the kernel clamps it to `somaxconn`). Not yet measured on Linux. Original text: **Listen backlog is 1024.** Arena opens up to 64,000 connections at once and sets `somaxconn` to 65535. Pass the system maximum. | Confirmed by reading: `listen(fd, 1024)` in `march_http_evloop.c` | `limited-conn`, `async`, every profile's ramp-up |
| P7 | **Covered** by Arena's validator passing on the `bastion-httparena` entry; a local test is still worth adding. Original text: **Request fragmentation.** Arena splits each of nine request shapes at every byte offset. | By reading, every partial prefix returns "incomplete"; not run | `baseline` validation. Add the same test locally. |
| P8 | **Done.** 64 KiB of every byte value echoes back exactly through a March handler over HTTP/1.1, h2c and h2 (`test_http2` in `test/test_https_native.ml`). Original text: **Binary-safe bodies.** `8gbit` echoes random bytes. | By reading, bodies carry their length in and out of the C layer; not run through March code | `8gbit` |
| P9 | **Done.** `Json.parse` rejects all 188 JSONTestSuite `n_` documents and round-trips all 75 in-contract `y_` ones through the reverse-and-rotate (`k=1` and a 9-digit `k`); `examples/http_arena.march` serves `POST /json?k=`, checked by `test/test_http_arena.sh` (1 MiB and 32-level bodies, keep-alive, 32 at once, a 4xx for malformed bodies). Original text: **The `json` profile.** `POST /json?k=`: parse any JSON document, reverse and rotate every array, and serialize it again. Arena checks answers during the run and validates against JSONTestSuite (188 documents that must be rejected, 73 that must round-trip). Integers to ±(2⁵³−1), non-integers keep a fraction, 32 levels of nesting, 1 MiB bodies. | Not checked against `stdlib/json.march` | `json`. Run JSONTestSuite against `Json.parse` first. |
| P10 | **Idle CPU and per-connection memory.** `latency-1m` charges CPU per request, including busy-waiting. `connections-1m` holds a million connections in 96 GiB. | Not measured | Those profiles. They are scored, so skipping them costs composite points. |
| P11 | **Done.** `d329a3396` answers a refused request with `400` and closes. Original text: **A malformed request never gets a `400`.** The pipeline parser treats a parse error like an incomplete request, so the connection waits for the header timeout. | Confirmed by reading: `march_http_parse_pipelined` in `runtime/march_http_parse_simd.c` | JSONTestSuite-style and smuggling tests; a plain conformance gap |
| P12 | **Listeners are IPv4-only**, and Arena's generators connect to `localhost`. | By reading; behaviour when `localhost` resolves to `::1` first not tested | Possibly everything; check first on the benchmark machine |
| P13 | **Done.** A `GET /ws` without a handshake now gets a `400` from the compiled servers (it was closed with no answer; the interpreter already answered `400`); the echo and `Close(1000)` are the handler's, as in `examples/http_arena.march`; `sleep_ms` no longer ends up to 1 ms early, so `/delay/MS` never answers before MS ms; 1000 delays parked at once in CI, and 8000 locally. Original text: **Profile-specific contracts:** `echo-ws` needs a 4xx for a non-upgrade `GET /ws` and the close code echoed; `async` (`GET /delay/{ms}`) holds 32,000 parked timers. | Not checked | `echo-ws`, `async` |

#### Profiles by phase

A scored profile that an entry skips counts as zero, so each phase subscribes
to everything that passes validation, even where the first numbers will be
poor.

| Phase | Entry | Profiles | Needs |
|---|---|---|---|
| **A** | `march` | `baseline`, `limited-conn`, `async`, `echo-ws`, `json`, `json-tls`, `uneven-con`, `latency-10k`, `latency-1m` | P6, P7, P9, P12, P13 (P1, P3, P11 are done), and a March release with them. No HTTP/2 and no new listener API. |
| **A2** | `march` | adds `connections-1m` | P10 measured: a million idle connections must fit in memory and hold a 5 s idle timeout |
| **B** | `march` | adds `json-comp`, `8gbit`, `static-tls`, `baseline-h2`, `baseline-h2c`, `json-h2c`, `static-h2` | P2, P4, P5, P8, 2A through hardening, and a March release |
| **C** | `bastion` | every profile above, plus `async-db` and `fortunes` | 2B and a Bastion release; Depot's Postgres pool sized from `DATABASE_MAX_CONN`; `fortunes` needs a real template engine in standard mode (Bastion's `.march.html` templates should qualify; confirm with the maintainers) |
| **D** | both | the `resilience` and `tls_check` flags | The security limits in 2A; a TLS listener on 9000; read those pages first |
| **Not planned** | | `unary-grpc`, `unary-grpc-tls`, `baseline-h3`, `gateway-*`, `production-stack` | gRPC needs trailers and protobuf; HTTP/3 is Part 3 |

Phase A is deliberately free of HTTP/2. It gets an entry through Arena's
validator and onto the board while 2A is being built, and it exercises the
Dockerfile and the Linux performance setup early.

#### The entry itself

- **Layout:** `frameworks/march/{Dockerfile, meta.json, forge.toml, src/…}`.
  Keep the source of truth in the March repo under `bench/arena/` and copy it
  into the Arena PR, so CI here builds and tests it.
- **Dockerfile:** a build stage that installs a released March toolchain and
  runs `forge build --release`, and a small runtime stage with the binary and
  its shared libraries (OpenSSL, brotli, zlib), or a static binary if the
  static-compile output covers those libraries.
- **`meta.json`:** `language: "March"`, `type` as the maintainers decide,
  `mode: "standard"`, the `tests` list for the current phase, `maintainers`,
  and `completeness`. The bare `march` entry may lose 2.5% for `routing`
  because `HttpServer` has plugs but no router; read the completeness page
  before deciding whether that's acceptable.
- **Environment:** cert paths from `/certs/server.crt` and `/certs/server.key`;
  dataset from `/data/dataset.json` (the `/json/{count}` responses are computed
  per request from it; caching them is forbidden); static files from
  `/data/static/`;
  `DATABASE_URL` and `DATABASE_MAX_CONN` for the Bastion entry. The server must
  start when Postgres isn't up yet and connect lazily.

#### Proving it locally

1. **Clone `HttpArena` and run `./scripts/validate.sh march`.** This is the
   gate. Run it in CI here (a nightly job) so a server change that breaks an
   Arena contract is caught before a maintainer finds it.
2. **Run `./scripts/benchmark.sh march <profile>`** on a Linux x86-64 machine
   with at least 32 cores. The macOS development machines can't produce
   meaningful requests-per-second numbers, and Docker's host networking differs
   there. **Open question: which machine.** A rented 64-core cloud instance for
   a few hours per milestone is the cheap answer.
3. **Profile with `perf`** on that machine before the first submission, and
   compare against two or three existing entries (one Rust, one Go, one small
   language) run on the same machine, so the first public numbers aren't a
   surprise.
4. **Open the PR**, then comment `/benchmark -f march`. Results are committed
   to the PR by Arena's bot and reach the board on merge.

#### Risks

- **A poor first showing is public.** Mitigation: step 3 above, and entering as
  `experimental`, which is hidden by default.
- **Arena's rules and profiles change.** Mitigation: the nightly validation
  job, and re-reading the profile pages at each phase.
- **The rules on what counts as "the framework's own" are judged by the
  maintainers.** Mitigation: ship compression and static handling as
  documented stdlib or Bastion features before submitting, and ask in the PR
  when unsure.
- **Skipped profiles score zero**, so a partial entry ranks low on the
  composite until Phase B. That is expected; say so in the PR.
- **Scale effects we haven't seen.** Nothing here has run on 64 hardware
  threads. Reference-count contention on shared values, the allocator, and
  `SO_REUSEPORT` balance are the likely surprises.

---

### Sequencing

Each numbered item is one PR or a short series. Items in the same step can run
in parallel.

| Step | March (2A and prerequisites) | Bastion (2B) | Arena (2C) |
|---|---|---|---|
| 1 | ~~P1, P11, P3~~ (done on main); P6 backlog; P7 fragmentation test; P12 checked on the benchmark machine | B1, now (it depends on nothing here) | Clone Arena, write the `march` entry for 8080 and 8081, find out what `validate.sh` rejects |
| 2 | ~~P9 JSONTestSuite; P13~~ (done: `examples/http_arena.march`, `test/test_http_arena.sh`). ~~HPACK and frame codec with unit tests~~ (done: RFC vectors, error rules, seeded random round trips and mutations; clean under ASAN and UBSan); ~~libFuzzer target~~ (done: `scripts/fuzz-h2.sh`) | | Phase A validation green locally; Linux benchmark machine chosen |
| 3 | **March release** with steps 1–2 | | **Submit Phase A.** Measure P10 on the benchmark machine |
| 4 | ~~P2 listeners, including per-listener ALPN~~ (done: `HttpServer.listener`, event-loop server) | B2 options | |
| 5 | ~~Protocol switch: ALPN, h2c sniffing, ready queue, one job at a time, request validation, per-stream failure~~ (done: `runtime/march_h2_conn.c`, on `Http2` listeners; h2spec 2.6.0 passes 146/146, and 147/147 with `--strict`, over TLS and h2c, and CI's `h2spec` job runs `scripts/h2spec.sh` whenever HTTP code changes). `HttpServer.http2()` / `protocols` for the main listener: done (builtin `http_server_set_main_protocols`) | | Phase A2 if P10 allows |
| 6 | ~~Several jobs per connection; taking unrun requests back from a parked job~~ (done: claim flags per request, `h2_take_back`; a parked handler holds up only its stream) | B3 WebSocket test | |
| 7 | ~~Flow control, the body budget, the output cap, the HTTP/2 timers~~ (done: the connection window is the body budget, credited back as each stream is answered; 4 MiB output cap on starting jobs; the engine's timers, `march_h2_conn_deadline`/`_tick`, behind the loop's `PH_H2` phase). The output cap is not configurable from March yet | | h2load numbers on the Linux machine; `perf` pass |
| 8 | ~~P4 compression plug; P5 static plug; P8~~ (done: `HttpCompress`, `HttpStatic`, and a binary echo over HTTP/1.1, h2c and h2) | B4; B5 | |
| 9 | ~~Hardening: every security limit, flood and smuggling tests, 100% h2spec~~ (done 2026-12-21: `specs/progress/2026-12-21-http2-hardening.md`). Coalesced writes and encode-side HPACK tuning wait for a profile on the Linux benchmark machine | B6–B9 | |
| 10 | **March release** with HTTP/2 behind the flag | **Bastion release** | **Submit Phase B** |
| 11 | HTTP/2 on forgepm.org; the decode-side header cache if profiling asks for it | Bastion end-to-end suite over HTTP/2 | **Submit Phase C** (`bastion` entry) |
| 12 | Client HTTP/2; default-on for TLS listeners | | Phase D flags |
| Later | RFC 8441 WebSockets, RFC 9218 priorities, streaming bodies, trailers and gRPC | | gRPC profiles; HTTP/3 with Part 3 |

Every step that changes user-visible behaviour carries its CHANGELOG entry,
its `specs/lang/` or stdlib doc update, and its `specs/progress/` file.

### Open questions

- **Benchmark machine.** Which Linux box runs the Arena harness (2C, "Proving
  it locally").
- **Listener API names.** `listener` with a protocol list, or separate
  builder functions.
- **`march` entry and the `routing` completeness flag.** Accept the 2.5%
  deduction, or add a small router to the stdlib.
- **Is Bastion already broken on March 0.9.0?** B1 says its Depot middleware
  can't compile there. Confirm by building it.
- **`connections-1m`.** Unknown until P10 is measured: per-connection memory
  and whether the loop's timers scale to a million entries.

---

## Part 3 — HTTP/3 / QUIC (Future)

Planned in `specs/plans/2026-12-22-quic-layer-plan.md`: a general QUIC layer
(vendored `ngtcp2`) with HTTP/3 (`nghttp3`) as its first consumer.

---

## Part 4 — Raw UDP (shipped as `stdlib/udp.march`)

`socket(AF_INET, SOCK_DGRAM, 0)` based API. Useful for DNS, NTP, game
protocols, custom binary protocols. Sendto/recvfrom with address tuples.
