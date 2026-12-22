# HTTP/2: `HttpServer.http_version`, stopping, and `reload_tls` with connections open

Plan: `specs/plans/http2-http3-udp-plan.md` (Part 2: "Protocol and request
identity", "Stopping"; Bastion's B8 needs the first). Open work:
`specs/todos/2026-12-14-http2-server.md`.

## `HttpServer.http_version(conn)`

`"HTTP/2"` or `"HTTP/1.1"`. The plan called it `protocol`, but `protocol` is a
March keyword (session types), so `HttpServer.protocol(conn)` does not parse.
Builtin `http_conn_is_h2(fd)` reads one byte per descriptor
(`runtime/march_https.c`), set when the event loop starts a connection's engine
and cleared before the fd closes. The interpreter answers `false`: its server
speaks HTTP/1.1 only.

## Stopping (`runtime/march_http_evloop.c`)

Two gaps, both shown on the runtime from before this change:

- A connection with no parked handler was dropped with no `GOAWAY`, and one with
  a parked handler was told only after the answer.
- After the answer was queued the connection closed at once and its events were
  no longer read. An answer larger than the client's flow-control window was cut
  (65,535 of 300,000 bytes arrived).

Now a stopping loop closes its listeners, sends every HTTP/2 connection a
`GOAWAY` naming the last stream it will answer, and goes on serving those
connections' events until each is finished. Later requests are refused with
`REFUSED_STREAM`, which tells a client it may send them elsewhere. Once the last
parked handler is back, clients have `progress_timeout` to take their answers; an
idle client that ignores the `GOAWAY` holds the stop for at most a second.

HTTP/1.1 is unchanged: a response still waiting on a full socket when the loop
stops is cut.

## Tests (`test/test_https_native.ml`)

- `http2_stop`: five connections across a SIGTERM (idle, parked, parked over TLS,
  a 300,000-byte answer, a client that stops reading), frame by frame.
- `http2_reload`: `reload_tls` with one connection idle and one handler parked.
  Both carry on; a new connection gets the new certificate and still `h2`. This
  already worked.
- `http2`: `http_version` over h2, h2c, HTTPS/1.1 and HTTP/1.1, from a handler
  that ran straight through and from one that parked.
