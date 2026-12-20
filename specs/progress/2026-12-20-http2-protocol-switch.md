# HTTP/2 protocol switch: the connection engine and the event-loop path

Plan: Part 2, track 2A of `specs/plans/http2-http3-udp-plan.md`, sequencing
step 5. Open work: `specs/todos/2026-12-14-http2-server.md`.

## What a user sees

`HttpServer.listener(server, port, transport, protocols)` accepts `Http2`.
A `Tls` listener offers it in ALPN; a `Cleartext` one takes HTTP/2 with prior
knowledge (h2c), and when it also lists `Http1` tells the two apart by the
client's first bytes (the 24-byte preface, compared as it arrives). A cleartext
listener with only `Http2` closes an HTTP/1.1 client. Handlers are unchanged:
each HTTP/2 request is the same `Conn -> Conn` call. The thread-pool server and
the interpreter still refuse any `Http2` listener at startup.

## Engine: `runtime/march_h2_conn.{c,h}`

Pure C, no I/O: bytes in (`march_h2_conn_feed`), complete requests out
(`march_h2_conn_next_request`), answers in (`march_h2_conn_respond`), bytes out
(`march_h2_conn_output`). On top of the step-2 codec it does:

- The connection preface, SETTINGS first, SETTINGS ACK, PING ACK, GOAWAY
  (ours with the last stream id; theirs stops new streams).
- Stream states, with each wrong frame mapped to the RFC 9113 §5.1 error (stream
  or connection): idle, half-closed (remote), closed; even and reused ids.
- Header blocks: CONTINUATION accumulation, a block-size cap and a CONTINUATION
  count cap (ENHANCE_YOUR_CALM), decoded even for refused or reset streams so
  HPACK stays in step.
- Request validation (§8.2, §8.3): lowercase token names, no CR/LF/NUL or edge
  whitespace in values, no connection-specific fields, `te` only `trailers`,
  pseudo-headers first, once, and complete; no CONNECT; `:scheme` matching the
  transport; `:path` origin form (`*` for OPTIONS only); `:authority` becomes
  `host`, and a differing `host` is a 400; split `cookie` fields joined;
  `content-length` checked against the body. Trailers are checked and dropped.
- Limits: header-list size and field count (431), `max_request_bytes` over
  headers plus body (413, the rest of the request cut with RST NO_ERROR),
  max concurrent streams (REFUSED_STREAM).
- Flow control both ways: receive windows replenished at half; send windows from
  SETTINGS and WINDOW_UPDATE, including a SETTINGS_INITIAL_WINDOW_SIZE change on
  open streams; overflow past 2^31-1 is FLOW_CONTROL_ERROR.
- Responses: status 0 is 200, out of range 500; names lowercased;
  connection-specific fields and the handler's `content-length` dropped (ours is
  added, except on 204/304 and on a HEAD answer, which keeps the handler's);
  `set-cookie` and `authorization` never indexed; a CR/LF/NUL in a header turns
  the answer into a 500 with a log line. A stream the client reset while its
  handler ran is answered into nothing.

## Event loop: `runtime/march_http_evloop.c`

`conn_state_t` gained `protos`, `h2_mode` (0 HTTP/1.1, 1 deciding, 2 HTTP/2)
and `h2`. A deciding connection reads with `march_recv_raw`
(`runtime/march_http_io.c`, no HTTP/1.1 parsing) until ALPN or the preface
decides; HTTP/1.1 then continues on the existing path with the bytes already
read. An HTTP/2 connection feeds every read to its engine and runs the ready
requests as one job of up to 32 (a hosted green thread, as an HTTP/1.1 batch);
one job per connection is in flight, and the connection reads nothing while a
write waits for the socket. A handler that fails answers 500, a WebSocket
upgrade 501, on its own stream only. Conns are built by `march_conn_from_h2`
(`runtime/march_http.c`). The codec and engine are now linked into every
program with the HTTP stack (`runtime/sources.list` role `http`).

## Tests

- `test/test_h2_conn.c` (`@test/runtest-h2-conn`, in `dune runtest`): a scripted
  client over the codec's writers drives the engine: handshake byte by byte, a
  bad preface, GET/HEAD/204, POST bodies and trailers, 14 malformed requests
  (each a stream error, the connection still serving after), host/authority and
  cookies, flow control, resets and the concurrency limit, stream-state errors,
  CONTINUATION (split, interrupted, flood), header and request limits, PING and
  GOAWAY, a smuggled response header, 100 streams answered out of order, and
  2000 random inputs. Clean under ASAN, UBSan and LeakSanitizer in a Linux
  container, and under UBSan on macOS. Goes red when the name-case rule is
  removed.
- `test/test_https_native.ml` `http2`: a compiled server with HTTP/2 on a TLS
  listener, a cleartext one beside HTTP/1.1, and an HTTP/2-only cleartext port,
  driven by `curl`: three requests on one connection, a POST body, a request
  header in and a response header out, a panicking handler failing only its
  stream, h2c, HTTP/1.1 on the shared port, a 300 KB body both ways (past the
  default window), and the HTTP/2-only port cutting off HTTP/1.1. Goes red when
  the status mapping is broken. `listeners_pool_refuses` now also covers an
  `Http2` set-up.

## h2spec

h2spec 2.6.0 against a compiled server (a TLS listener offering `h2` and an
HTTP/2-only cleartext port), on macOS: 146/146 over both TLS and h2c, five runs
each, and 147/147 with `--strict`. The first run failed two h2c cases (3.8/1,
7/1: a GOAWAY then a PING), which exposed a real bug: once the engine was
finished the loop closed the socket with the peer's PING unread, and the kernel
answered with a reset, which can also destroy the server's own last frames
before the peer reads them. The loop now closes HTTP/2 connections the
lingering way (`h2_linger`/`h2_drain`, `h2_mode` 3): shut our side, discard
what still arrives, close on the peer's EOF or after `header_secs`. The
`http2` end-to-end test now sends GOAWAY then, later, a PING, and fails with
"connection reset by the server" when the old close is put back.

`scripts/h2spec.sh` makes the run repeatable: it compiles
`test/h2spec/server.march`, downloads the pinned h2spec (version and SHA-256 in
the script), and runs `--strict` over TLS and h2c. CI's `h2spec` job runs it on
pull requests and pushes that touch `runtime/march_{http,h2,hpack,tls}*`,
`stdlib/http_server.march`, `stdlib/tls.march`, `test/h2spec/` or the script
(`h2spec-gate` decides from the changed files). Pointed at a runtime copy
without the lingering close (`MARCH_RUNTIME_DIR`), the script fails with the
two GOAWAY cases.

## Not done here

- `HttpServer.http2(server)` for the main listener.
- Several jobs per connection, reading while a job runs, HTTP/2's own timers
  (a PING still refreshes the idle deadline), and the output cap: step 6 and 7.
