# March HTTP and Networking Features

## Overview

March provides a comprehensive, layered HTTP and WebSocket implementation spanning three layers:

1. **Layer 1 (Http)**: Pure data types for HTTP requests/responses, URL parsing, and header manipulation
2. **Layer 2 (HttpTransport)**: Low-level TCP connection and raw HTTP/1.1 request-response exchange
3. **Layer 3 (HttpClient)**: High-level composable client with step pipeline, redirects, retries, and streaming

Additionally, March provides an **HTTP server** (via HttpServer module) with request/response handling, Plug-style middleware, and WebSocket upgrade support. The entire stack is implemented with both March stdlib and a C runtime for performance-critical operations.

## Architecture Layers

### Layer 1: Http Module (`stdlib/http.march`)

Pure data types with no I/O. All HTTP libraries depend on this.

**Key Types** (lines 7-21):
- `Method` (line 9): Get | Post | Put | Patch | Delete | Head | Options | Trace | Connect | Other(String)
- `Scheme` (line 11): SchemeHttp | SchemeHttps
- `Status` (line 13): Status(Int)
- `Header` (line 15): Header(String, String)
- `Request(body)` (line 19): Full request with method, scheme, host, port, path, query, headers, and body
- `Response(body)` (line 21): Response with status, headers, and body

**Key Functions**:
- `method_to_string` (line 25): Convert Method variant to HTTP method string
- `status_code`, `status_ok`, `status_created`, etc. (lines 42-55): Status helpers
- `is_success`, `is_redirect`, `is_client_error`, `is_server_error` (lines 57-80): HTTP status classification
- `parse_url` (line 217): Parse HTTP/HTTPS URLs into Request values
- `get_header`, `get_request_header` (lines 189-213): Case-insensitive header lookup
- `set_method`, `set_scheme`, `set_host`, `set_body`, `set_header` (lines 118-159): Request modification helpers

### Layer 2: HttpTransport Module (`stdlib/http_transport.march`)

Low-level TCP and HTTP/1.1 request-response handling. Does **not** close connections; the caller manages the `Socket`'s lifetime.

**Key Types** (lines 14-20):
- `TransportError`: ConnectionRefused | ConnTimeout | SendError | RecvError | ConnParseError | Closed

**Key Functions**:
- `connect(req)`: Open TCP connection to request host:port, returns `Ok(Socket)` or Err
- `request_on(s, req)`: Send request on an open `Socket`, receive response (for keep-alive); `Err(Closed)` once it is closed
- `stream_request_on(s, req, on_chunk)`: Stream response body with callback
- `request(req)` (line 129): One-shot: connect, send, receive, close automatically
- `simple_get(url)` (line 170): Convenience wrapper for GET requests

**Connection Lifecycle**:
- Single connection: `request()` opens, sends, receives, closes
- Keep-alive: Caller opens with `connect()`, reuses the `Socket` with `request_on()`, closes it with `Socket.close()`
- Streaming: Use `stream_request_on()` to process body chunks without buffering

### Layer 3: HttpClient Module (`stdlib/http_client.march`)

High-level composable client with Req-style pipeline (request steps → transport → response steps).

**Key Types** (lines 15-34):
- `Client`: Stores request steps, response steps, error steps, redirect/retry config
- `HttpError`: Wraps transport errors, step errors, redirect limits

**Step Pipeline**:
- **Request steps** (lines 136-145): Transform request before sending (auth headers, base URL, etc.)
- **Response steps** (lines 147-156): Transform response after receiving
- **Error steps** (lines 158-167): Recovery strategies for errors
- Executed left-to-right; first error stops pipeline

**Key Functions**:
- `new_client()` (line 43): Create bare client with no steps
- `add_request_step`, `add_response_step`, `add_error_step` (lines 58-77): Register steps
- `with_redirects(client, max)` (line 83): Enable redirect following
- `with_retry(client, max_attempts, backoff_ms)` (line 90): Enable retry with backoff
- `run(client, req)` (line 253): Execute full pipeline (request steps → transport → redirects → response steps)
- `with_connection(client, url, callback)`: Keep-alive connection reuse. The callback gets an
  affine `Connection`; `request_on(conn, req)` returns `(conn, result)`, the connection to use
  next and the result. `close(conn)` closes it at a known point.
- `stream_get(client, url, on_chunk)` (line 318): Stream body with callback

**Built-in Steps**:
- `step_default_headers` (line 380): Add User-Agent and Accept headers
- `step_bearer_auth(token)` (line 387): Add Bearer token authorization
- `step_basic_auth(user, pass)` (line 395): Add Basic auth header
- `step_base_url(base)` (line 403): Prepend base URL
- `step_content_type(ct)` (line 424): Set Content-Type header
- `step_raise_on_error` (line 432): Reject 4xx/5xx responses

### HTTP Server: HttpServer Module (`stdlib/http_server.march`)

Request-response handler with Plug-style middleware pipeline.

**Key Types** (lines 14-35):
- `Upgrade`: NoUpgrade | WebSocketUpgrade(WsSocket -> Unit)
- `Conn` (lines 21-35): 13-field request-response struct
  - Fields 0-6: Request metadata (socket, method, path, path_info, query_string, headers, body); the socket is a `Socket` borrowed from the server (closed when the connection ends)
  - Fields 7-9: Response (status, headers, body)
  - Fields 10-12: Halted flag, assigns, upgrade

**Conn Accessors** (lines 39-89):
- `method`, `path`, `path_info`, `query_string`: Request metadata
- `req_headers`, `req_body`: Raw request
- `status`, `resp_headers`, `resp_body`: Response components
- `halted`, `assigns`, `conn_upgrade`: Control flags
- `fd`: the socket's descriptor, `@[stdlib_internal]`
- `test_conn(method, path, headers, body)`: a request `Conn` over a closed socket, for handler unit tests

**Conn Transforms** (lines 120-175):
- `put_resp_header(conn, name, value)` (line 120): Add response header
- `assign(conn, key, value)` (line 127): Store user data in assigns
- `send_early_hints(conn, headers)`: Opt in to an immediate HTTP/1.1 103 with
  its own headers, then continue the pipeline to produce the final response
- `send_resp(conn, status, body)` (line 136): Set response + mark halted
- `halt(conn)` (line 144): Mark as halted (stops pipeline)
- `text`, `json`, `html`, `redirect` (lines 153-175): Convenience response helpers

**Pipeline and Server** (lines 179-231):
- `run_pipeline(conn, plugs)` (line 179): Execute list of plugs in order, stops when halted
- `new(port)` (line 196): Create server config
- `plug(server, p)` (line 200): Add middleware plug
- `max_connections(server, n)`, `idle_timeout(server, secs)` (lines 207-217): Configure
- `max_request_bytes(server, n)`: the most one request (request line, headers and body)
  may take, default 32 MiB; see "Request size limit" below
- `listen(server)` (line 221): Start blocking server (calls `http_server_listen` builtin)

### HTTPS (`HttpServer.tls`)

`HttpServer` serves HTTP/1.1 over TLS on both server implementations, with
`wss://`, certificate rotation without a restart, and per-phase timeouts.
Design: `specs/2026-11-05-https-server-design.md`; it needs a compiled build
(the interpreter refuses an HTTPS `listen` with a message saying so).

```march
Authority.must(HttpServer.new(443)
|> HttpServer.tls(HttpServer.TlsFiles(
     "/etc/letsencrypt/live/example.com/fullchain.pem",
     "/etc/letsencrypt/live/example.com/privkey.pem"))
|> HttpServer.plain_listener(80, [HttpAcme.webroot("/var/www/acme"),
                                  HttpServer.redirect_to_https(443)])
|> HttpServer.plug(router)
|> HttpServer.listen())
```

- **Certificate source**: `TlsFiles(cert_path, key_path)` (PEM files: the full
  chain, leaf first, and its key) or `TlsPem(cert, key)` (the text itself).
- **Startup**: a missing, unreadable or mismatched pair stops `listen` before
  anything is bound (`HttpServer.listen: <file>: <reason>`, nonzero exit). An
  expired certificate is served with a warning. `tls_wait_for_cert(server)`
  is the bootstrap mode for a first certificate: missing files are not fatal,
  the plain listener and the poller start, and the HTTPS port is bound when the
  first valid pair is installed.
- **Rotation**: with `TlsFiles`, the pair is re-read every `tls_poll_interval`
  seconds (default 60, `0` = off) and installed when its content changed. A
  pair that does not load, does not match or has expired is refused once
  (`march: https: refused certificate …`) and the current one stays.
  `HttpServer.reload_tls(src)` does the same on demand and returns the reason
  as `Err`. New connections get the new certificate; open ones keep theirs.
- **Timeouts** (both server modes): `tls_handshake_timeout` (10 s),
  `idle_timeout` (60 s, keep-alive with no request; previously ignored by the
  event loop and fixed at 10 s on the pool), `header_timeout` (30 s from a
  request's first byte), `progress_timeout` (30 s without progress reading a
  body or writing a response; a slow transfer that keeps moving is never cut).
  An upgraded WebSocket is not subject to them.
- **TLS settings**: TLS 1.2 minimum, OpenSSL's default ciphers, the hybrid
  post-quantum group first (as `Tls` clients), ALPN from the listener's protocol
  list (`http/1.1` unless a `listener` says otherwise), renegotiation
  off, no early data, one certificate (no SNI selection: a client that sends no
  server name gets it too).
- **`plain_listener(server, port, plugs)`**: a second, plain-HTTP port served by
  the same `listen` with its own pipeline. `redirect_to_https(port)` (301 for
  GET/HEAD, 308 otherwise, 400 without `Host`), `HttpAcme.webroot(dir)` (serves
  certbot `--webroot` challenge files; tokens outside base64url are 404) and
  `acme_responder(lookup)` (challenges from memory) are the plugs for it.
- **`listener(server, port, transport, protocols)`**: an extra port on the
  server's own plugs, `Cleartext` or `Tls`, speaking `protocols` (`Http1`,
  `Http2`), offered in ALPN in that order. `Http2` over `Cleartext` is h2c with
  prior knowledge, told from HTTP/1.1 by the first bytes when both are listed.
  Up to 8 extra listeners (`plain_listener` included), event-loop server only
  past one plain HTTP/1.1 port, and for any `Http2`. HTTP/2 requests reach the
  same `Conn -> Conn` handlers; the engine is `runtime/march_h2_conn.c`. One
  HTTP/2 connection runs many handlers at once: a handler that waits (a
  database call, `sleep_ms`) holds up only its own stream. Request bodies held
  at once per connection are capped at `max_request_bytes` (the connection's
  flow-control window), no new handler starts while 4 MiB of output is queued,
  and the connection is timed by its own rules: `idle_timeout` only while no
  stream is open (PING does not count), `header_timeout` for the preface and an
  unfinished header block, and `progress_timeout` for each request body (the
  stream is reset) and for output that stops moving (the connection is
  closed). Floods end the connection with `GOAWAY(ENHANCE_YOUR_CALM)`: per 30
  seconds, 1,000 stream resets by either side, 1,000 `PRIORITY`, 1,000 empty
  frames, 1,000 tiny `WINDOW_UPDATE`s or 100 `SETTINGS`; or 1,000 replies
  waiting unread. Over TLS 1.2, `h2` is agreed only with an ephemeral key
  exchange and an AEAD cipher. A request without exactly one plain host is
  answered 400, as on HTTP/1.1.
- **`protocols(server, ps)` / `http2(server)`**: what the server's own port
  speaks, default `[Http1]`. `http2` is `[Http2, Http1]`: over TLS a browser
  gets HTTP/2 by ALPN and an HTTP/1.1-only client (a WebSocket upgrade) still
  gets HTTP/1.1; on a cleartext port it adds h2c with prior knowledge. Same
  limits as an `Http2` listener (event-loop server, compiled build).
- **`http3(server)`**: HTTP/3 on the UDP port with the server's own number, for the same plugs. Needs `tls` and the
  event-loop server (`listen` refuses otherwise), a compiled build, and OpenSSL 3.5 or later where the program is
  compiled (a compile error otherwise). A loop thread of its own runs it (`runtime/march_h3_host.c`, with the engine
  `runtime/march_h3_conn.c`), and only a program that calls `http3` links QUIC. It takes the server's certificate,
  also a renewed one, and its timeouts and `max_request_bytes`. Once the UDP port is open, answers over HTTP/1.1
  and HTTP/2 on the server's own port carry `Alt-Svc: h3=":PORT"`, which is how a browser finds it; a handler's own
  `alt-svc` header wins, and extra listeners send none. If the UDP port cannot be opened, the server says so and goes
  on without HTTP/3.
- **`scheme(conn)`**: `"https"` for a connection that arrived over TLS.
- **`http_version(conn)`**: `"HTTP/3"`, `"HTTP/2"` or `"HTTP/1.1"`.
- **`peer_addr(conn)`**: the client's numeric IP. The server records it, the
  scheme and the version on the connection's `Socket` box when it makes the box
  (`conn_meta_t`, `runtime/march_http.c`), so none of the three looks anything up
  by descriptor, and all three still answer for a conn kept after its connection
  closed.
- **Stopping** (SIGTERM, SIGINT) with HTTP/2 connections open: each client gets a
  `GOAWAY`, the answers already owed are sent in full, and later requests are
  refused. Once the last handler is back, clients have `progress_timeout` to take
  their answers.
- **Capabilities**: serving HTTPS and `reload_tls` need `IO.NetListen`;
  `HttpAcme.webroot` needs `IO.FileRead`. `HttpServer` declares no `needs` beyond
  `IO.NetListen`, so modules that import it declare nothing new.

Runtime: `runtime/march_tls_session.c` (one TLS session over OpenSSL memory
BIOs, driven by each server's own socket I/O), `runtime/march_tls_server.c`
(the certificate slot, the poller, and the fd → session registry the
WebSocket functions use for `wss://`), `runtime/march_https.c` (the builtins
and the process-wide configuration). One HTTPS server per process.

#### Deploying with certbot

1. **First certificate.** Either stop the server and run
   `certbot certonly --standalone -d example.com` once, or start the server in
   bootstrap mode (`tls_wait_for_cert()`, with `plain_listener(80, [HttpAcme.webroot(dir), …])`)
   and run `certbot certonly --webroot -w <dir> -d example.com`; the HTTPS port
   opens within one poll interval of certbot writing the files.
2. **Renewals** need nothing: `certbot renew` (its timer) replaces the files and
   the poller installs them. No `--deploy-hook` restart is needed.
3. **Docker**: mount the whole `/etc/letsencrypt` directory, not the `live/`
   files: `live/` holds symlinks into `archive/`, which must resolve inside the
   container.
4. **Ports 443/80** need root, `CAP_NET_BIND_SERVICE`
   (`setcap cap_net_bind_service=+ep <binary>`), or a port mapping
   (`-p 443:8443 -p 80:8080`) to an unprivileged port.
5. Build with `march --compile` / `forge build`; `forge run` (the interpreter)
   does not serve HTTPS.

`examples/https_hello.march` is a complete server in this shape.

### Static files and compression (`HttpStatic`, `HttpCompress`)

Two plugs in modules of their own, so `HttpServer` keeps its single `needs
IO.NetListen`:

- **`HttpStatic.serve(root)`** / **`serve_with_prefix(root, prefix)`**
  (`stdlib/http_static.march`, needs `IO.FileRead`): answers `GET` and `HEAD`
  for a file under `root` and passes every other request on. It sends the
  content type from the extension, a strong ETag from size and mtime (a
  matching `If-None-Match` gets `304` without reading the file), a year-long
  immutable `Cache-Control` for a fingerprinted name and an hour otherwise, and
  a precompressed `<file>.br` or `<file>.gz` sibling, with `Content-Encoding`
  and `Vary: Accept-Encoding`, to a client that accepts it. The path is
  percent-decoded before the traversal check (`..` segments, backslash, NUL).
  **`serve_indexed(root, prefix)`** lists the files once, when the plug is
  built, and never touches the disk for any other path.
- **`HttpCompress.wrap(plug)`** / **`response(conn)`**
  (`stdlib/http_compress.march`): compresses a 2xx response (not 204 or 206)
  of a compressible type (text, JSON, JavaScript, XML/SVG, wasm) and at least
  256 bytes, with zstd, brotli or gzip by `Compress.best_encoding`. It adds
  `Vary: Accept-Encoding` to every such response, makes a strong ETag weak on
  a compressed copy, and leaves alone a response that already has a
  `Content-Encoding`. Built on `HttpServer.put_resp_body` and
  `HttpServer.delete_resp_header`. A program using it links zlib, libzstd and
  brotli.

Both come from Bastion's `Static` and the HTTP Arena plan (P4, P5 in
`specs/plans/http2-http3-udp-plan.md`): Arena requires compression and static
files to come from the framework, not the entry.

### WebSocket Module (`stdlib/websocket.march`)

WebSocket frame handling and multiplexed I/O.

**Key Types** (lines 9-13):
- `WsFrame`: TextFrame(String) | BinaryFrame(String) | Ping | Pong | Close(Int, String)
- `WsSocket`: WsSocket(Int), wraps socket fd
- `SelectResult`: WsData(WsFrame) | ActorMsg | Timeout

**Key Functions** (lines 17-50):
- `upgrade(conn, handler)` (line 17): Mark conn for WebSocket upgrade with handler closure
- `recv(socket)` (line 26): Receive next frame (blocks)
- `send_frame(socket, frame)` (line 33): Send frame
- `close(socket, code, reason)` (line 40): Send close frame
- `select(socket, timeout_ms)` (line 46): Wait on socket OR actor messages OR timeout

## C Runtime Implementation

All heavy lifting is in C for performance. March code calls these builtins which are compiled to LLVM extern declarations.

### TCP Layer (`runtime/march_http.c`)

**Socket Management** (lines 110-255):
- `march_tcp_listen(port)` (line 110): Create listening socket, set SO_REUSEADDR, listen backlog 128. Returns fd or -1.
- `march_tcp_accept(listen_fd)` (line 129): Accept one connection, returns client fd or -1.
- `march_tcp_close(fd)` (line 253): Close socket.

**HTTP Request Reception** (`march_tcp_recv_http`, lines 140-230):
- Reads byte-by-byte until `\r\n\r\n` (header terminator)
- Parses Content-Length from headers
- Reads body bytes if Content-Length specified
- Returns march_string with headers + body, or NULL on error
- Max 1MB receive (enforced by caller)
- Handles partial reads and allocates growable buffers

**Send All** (`march_tcp_send_all`, lines 234-251):
- Loops on short writes using `send()`
- Returns Ok(Unit) or Err(String) with error message

### HTTP Parsing and Serialization

> **Additional C modules.** Beyond `march_http.c`, the runtime splits performance-critical HTTP work into:
> - `runtime/march_http_parse_simd.c`: SIMD (SSE4.2 `PCMPESTRI`) request parser; the default request-reception path delegates here unless built with `MARCH_HTTP_DISABLE_SIMD`
> - `runtime/march_http_io.c`: non-blocking I/O state machines (`march_set_nonblocking`, `march_recv_nonblocking`) used by the event loop
> - `runtime/march_http_response.c`: zero-copy HTTP/1.1 response builder with cached status lines and a cached `Date` header

**Request Parsing** (`march_http_parse_request`, lines 265-351):
- Input: Raw HTTP request string
- Finds `\r\n\r\n` to separate headers and body
- Parses request line: "METHOD PATH HTTP/1.x"
- Extracts method, path (with optional query), headers
- Returns Ok(tuple(method_str, path_str, headers_list, body_str)) or Err(reason)
- Headers returned as linked list of Header(name, value) pairs

**Response Serialization** (`march_http_serialize_response`, lines 358-438):
- Input: status code, headers list, body string
- Outputs full HTTP/1.1 response with:
  - Status line: "HTTP/1.1 200 OK\r\n"
  - Headers from list (custom + auto Content-Length)
  - Blank line
  - Body bytes
- Uses growable buffer; returns march_string

**Status Code → Reason Mapping** (lines 360-376):
- 200 "OK", 201 "Created", 204 "No Content", 301 "Moved Permanently", 302 "Found", 304 "Not Modified"
- 400 "Bad Request", 401 "Unauthorized", 403 "Forbidden", 404 "Not Found", 405 "Method Not Allowed"
- 500 "Internal Server Error", 101 "Switching Protocols"

### Request size limit (`HttpServer.max_request_bytes`)

Both server modes buffer a whole request before the plug pipeline runs, so
the limit is enforced in the runtime, before any plug (authentication
included) and on every route. `march_http_max_request()` (`runtime/march_https.c`)
is the cap: `MARCH_HTTP_MAX_REQUEST_BYTES` when set to a positive integer (an
operator override, read once), else `HttpServer.max_request_bytes` (builtin
`http_server_set_max_request`, set by `listen`/`spawn_n` with the other
options), else 32 MiB, the value both servers hard-coded before.

- **Early refusal.** Once a request's headers are in, `march_http_request_over_cap`
  (`runtime/march_http_io.c`) adds the header bytes to its `Content-Length`
  (read saturating, so a 20-digit value cannot wrap under the cap); over the
  cap, the server sends `413 Payload Too Large` with `Connection: close` and
  closes without reading the body. An oversized upload therefore costs one
  read's worth of buffer, not the cap.
- **Bytes received.** A request with no `Content-Length` (or headers that never
  end) is refused once it holds `cap` bytes and is still incomplete. The read
  buffer never grows past the cap (64 KB initially, doubling).
- **Memory held.** The event loop drops a grown read buffer when the request
  is consumed and when a connection returns to the free list; the pool shrinks
  its buffer back to 64 KB between requests. Before this, a pooled event-loop
  connection kept its largest buffer for the life of the thread.
- **Both modes and TLS**: the event loop used to close silently at the cap and
  the pool sent no 413 over TLS; both now answer 413 on plain and TLS
  connections. The interpreter's development server does not enforce it.
- **Not done: a global byte budget.** A cap on bytes buffered across all
  connections was considered and left out: per-request cap x connection limit
  already bounds the total (`max_request_bytes` x `max_connections`), the
  early refusal means only requests that fit the cap are ever buffered in
  full, and a shared counter would need accounting at every buffer
  grow/shrink/free in both servers plus a policy for which connection to
  refuse when the budget is hit (a legitimate upload mid-body, or the next
  one). An app that needs a tighter total bound lowers `max_connections`.
- **Known limit**: closing a socket that still has unread body bytes makes the
  kernel send RST, which can discard the 413 before the client reads it, so a
  client that streams its body without waiting may see a reset instead. A
  client that sends `Expect: 100-continue` (curl does for bodies over 1 MiB)
  waits and gets the 413.

Tests: `test/test_http_native.ml`, `run_size_cap_e2e` (both modes; at-cap
request served, 413 from headers alone above it, unterminated headers at the
cap, the env override, and the unchanged 32 MiB default).

### HTTP Server Accept Loop (`march_http_server_listen`)

**Architecture**:
- **Default: thread pool** (`runtime/march_http.c`). A `select()` accept loop enqueues accepted fds onto a bounded work queue; pool workers dequeue them and run `connection_thread`, which owns the connection for its whole keep-alive lifetime. Because a worker is occupied for that lifetime, **the worker count is the concurrent-connection limit**, so the pool is elastic: it starts at `ncpus*2` and grows on demand up to `max_connections` (default `MARCH_HTTP_POOL_MAX_SIZE` = 1024) as connections arrive. Workers are ordinary blocking OS threads, so a handler may do blocking I/O (a synchronous DB call) without stalling other connections. That is why this, not the event loop, is the default.
- **Opt-in: event loop** (`runtime/march_http_evloop.c`, `march_evloop_server_listen`). Selected by setting `MARCH_HTTP_EVLOOP=1` **at run time**; both implementations are compiled into every March binary, so no rebuild is needed. (`-DMARCH_HTTP_USE_EVLOOP` at build time still forces it on unconditionally.) It uses **kqueue (macOS/BSD) / epoll (Linux)** with one thread per core, each owning a private `SO_REUSEPORT` listener and its own loop that accepts, reads non-blocking (`march_http_io.c`), runs the pipeline, and writes the response.

  **On Linux it is substantially faster**: measured on an idle 4-vCPU Ubuntu 24.04 box (kernel 6.8), wrk `-c256`, order-swapped, switching implementation at runtime within one binary: thread pool 45,990/51,018 req/s at 47.46/43.04 CPU-µs per request; event loop **76,488/80,416 req/s at 27.35/24.76 CPU-µs**; +61% throughput and −42% CPU per request. The macOS/kqueue gap is much smaller (21% CPU, and the event loop loses on req/s to a scheduling artifact), so this is a Linux-specific win.

  **The constraint that keeps it off by default is real:** loop threads must never block. A handler performing synchronous I/O (a blocking database call) stalls every other connection sharing that thread. Enable it for I/O-light, high-concurrency services; leave it off when handlers block.

  > This document previously described the event loop as the default. It has not been since it was made opt-in; every March HTTP server runs the thread pool unless `MARCH_HTTP_EVLOOP` is set.

**Connection Handler** (`connection_thread`, lines 584-745):
1. Read raw HTTP request via `march_tcp_recv_http`
2. Parse request: `march_http_parse_request`
3. Convert method string → Method ADT variant (tags 0-8 for standard methods, tag 9 for Other(String))
4. Split path on "/" into path_info list (filter empty segments)
5. Build Conn heap object (13 fields, 120 bytes total)
6. Call pipeline closure: `Conn -> Conn` using reference-counted borrowing
7. Check upgrade field for WebSocket (tag 1)
8. If WebSocket: perform handshake, call handler, close
9. If HTTP: extract status/headers/body from Conn, serialize response, send, close

**Key Details**:
- Reference counting for closures (pipeline is shared across threads)
- Closures passed as function pointers to `connection_thread`
- Perceus RC protocol: inc_rc before each call to keep borrowed closure alive
- Default response status: 200 if not set by pipeline
- Parse errors return 400, execution errors return 500

### WebSocket Implementation

**Handshake** (`march_ws_handshake`, lines 802-827):
- Combines Sec-WebSocket-Key header with magic string: `258EAFA5-E914-47DA-95CA-C5AB0DC85B11`
- SHA-1 hash the concatenation (160-bit output)
- Base64 encode the 20 bytes
- Send HTTP 101 response with Sec-WebSocket-Accept header

**Frame Reception** (`march_ws_recv`, lines 848-965):
- Reads 2-byte header: FIN (1 bit) | RSV (3) | opcode (4)
- Payload length: 7-bit value, or 126 (read 2-byte ext), or 127 (read 8-byte ext)
- If masked: read 4-byte mask key and unmask payload
- Opcode dispatch:
  - 0x1: Text → TextFrame(String) tag 0
  - 0x2: Binary → BinaryFrame(String) tag 1
  - 0x8: Close → Close(code, reason) tag 4
  - 0x9: Ping → Ping tag 2
  - 0xA: Pong → Pong tag 3
- Error or closed connection returns Close(1001, "going away")
- Max payload 16MB

**Frame Sending** (`march_ws_send`, lines 968-1046):
- Builds frame header: FIN=1 | opcode
- Payload length encoding: <126 (1 byte), 126-65535 (3 bytes), >65535 (10 bytes)
- No masking for server→client frames
- Sends header then payload

**Select** (`march_ws_select`, lines 1054-1130):
- Wait on WebSocket OR actor notification pipe OR timeout
- Prioritizes actor messages if both ready
- Returns WsData(WsFrame) tag 0, ActorMsg tag 1, or Timeout tag 2
- Uses POSIX `select()` with fd_set

### Cryptography Support

**SHA-1** (`runtime/sha1.c`, lines 12-72):
- RFC 3174 implementation
- 160-bit hash for WebSocket handshake
- Message padding, 512-bit block processing, 80-round compression
- No external dependencies

**Base64** (`runtime/base64.c`, lines 13-50):
- Encode only (no decode)
- Groups bytes into 4 base64 chars
- Handles partial groups with padding
- Used for Sec-WebSocket-Accept header

### TLS / HTTPS (`runtime/march_tls.c`)

HTTPS is supported via an **OpenSSL-backed TLS layer**:
- `march_tls_client_ctx` / `march_tls_server_ctx`: create SSL contexts
- `march_tls_connect(fd, ctx, hostname)`: wrap a connected socket as a TLS client (SNI via `hostname`)
- `march_tls_accept(fd, ctx)`: wrap an accepted socket as a TLS server
- `march_tls_read` / `march_tls_write`: TLS I/O

These are wired into the compiler in `lib/tir/llvm_emit.ml` (`mangle_extern` maps `tls_connect → march_tls_connect`, `tls_accept → march_tls_accept`, etc.). On the stdlib side, `stdlib/http_transport.march` intentionally turns down `https://` requests with `SchemeNotSupported` and directs callers to the **`Tls` module** (`stdlib/tls.march`), which provides `Tls.connect` and `Tls.https_get` and routes `https://` traffic through the TLS runtime.

## Heap Object Layout

March uses uniform heap layout for all objects:
```
offset  0: int64_t  rc         // reference count (atomic)
offset  8: int32_t  tag        // variant tag
offset 12: int32_t  pad        // alignment padding
offset 16+: fields (8 bytes each)
```

**march_string** (special):
```
offset  0: int64_t  rc
offset  8: int64_t  len        // byte length
offset 16: char     data[len+1] // null-terminated
```

**Conn** (120 bytes):
- Field 0 (offset 16): pointer to the connection's `Socket` (a TCP_BORROWED handle box, one per connection: `march_http_conn_sock`)
- Field 1-9 (offsets 24-88): pointers to Method/String/List/Int objects
- Field 10-12 (offsets 96-112): pointers to Bool/List/Upgrade objects

**List** (linked list):
- Nil: tag=0, no fields
- Cons: tag=1, field0=head (pointer), field1=tail (pointer)

**Result**:
- Err: tag=0, field0=error (pointer)
- Ok: tag=1, field0=value (pointer)

## LLVM Compilation

HTTP/WebSocket builtins are declared as external functions in generated LLVM IR.

**Function Mapping** (`lib/tir/llvm_emit.ml`, lines 268-279, 1432-1443):

| March Function | C Runtime | LLVM Type Signature |
|---|---|---|
| `tcp_listen` | `march_tcp_listen` | `i64 (i64)` |
| `tcp_accept` | `march_tcp_accept` | `i64 (i64)` |
| `tcp_recv_http` | `march_tcp_recv_http` | `ptr (i64, i64)` |
| `tcp_send_all` | `march_tcp_send_all` | `void (i64, ptr)` |
| `tcp_close` | `march_tcp_close` | `void (i64)` |
| `http_parse_request` | `march_http_parse_request` | `ptr (ptr)` |
| `http_serialize_response` | `march_http_serialize_response` | `ptr (i64, ptr, ptr)` |
| `http_server_listen` | `march_http_server_listen` | `void (i64, i64, i64, ptr)` |
| `ws_handshake` | `march_ws_handshake` | `void (i64, ptr)` |
| `ws_recv` | `march_ws_recv` | `ptr (i64)` |
| `ws_send` | `march_ws_send` | `void (i64, ptr)` |
| `ws_select` | `march_ws_select` | `ptr (i64, ptr, i64)` |

## Interpreter Support (`lib/eval/eval.ml`)

The interpreter provides pure OCaml implementations for development/testing:

**TCP Functions** (lines 1868-1932):
- `tcp_connect`: Uses OCaml Unix module with getaddrinfo
- `tcp_send_all`: Loop over Unix.send
- `tcp_recv_all`: Receive into buffer up to timeout
- `tcp_close`: Close file descriptor

**HTTP Functions** (lines 1933-2247):
- `tcp_recv_http`: Full HTTP request reception (headers + body)
- `tcp_recv_http_headers`: Headers only with Content-Length and Transfer-Encoding detection
- `tcp_recv_chunk`: Fixed-size receive
- `tcp_recv_chunked_frame`: Chunked transfer encoding frame parser
- `http_serialize_request`: Build raw HTTP request string; `Err(reason)` instead when the method, host, path, query or a header would smuggle a second request (field rules in `lib/eval/http_request_check.ml`, C twin in `runtime/march_http.c`)
- `http_parse_response`: Parse status + headers + body from response string

## Test Coverage

### Unit Tests

**HTTP Native Tests** (`test/test_http_native.sh`):
- Compiles `examples/http_hello.march` to native executable
- Tests:
  - GET / → "Hello from compiled March!" (200)
  - GET /nonexistent → 404 status

### Benchmarks

Performance benchmarks under `bench/`:
- `http_get.march`: Fetch single URL
- `http_get_close.march`: Repeated single-request pattern (new connection per request)
- `http_get_keepalive.march`: Keep-alive connection reuse

### Examples

**http_hello.march**: Simple "Hello World" HTTP server
- Single route: GET / → 200 OK with text
- Catch-all: everything else → 404

**http_requests.march**: Demonstration of all three layers
- Layer 2: Direct `HttpTransport.simple_get()`
- Layer 3: `HttpClient` with request steps
- Shows GET and POST via public APIs

**http_streaming.march**: Streaming patterns
- Print chunks as received
- Count bytes without buffering
- Chunked transfer encoding handling

**https_hello.march**: HTTPS with a certbot certificate
- `tls(TlsFiles(...))` in bootstrap mode, plain port 80 answering ACME challenges and redirecting
- `POST /upload` echoes the byte count; `/ws` is a `wss://` echo that also pushes `tick <n>`

**counter_server.march**: Actor + HTTP server integration
- Spawned actor manages counter state
- GET /count, POST /increment, POST /decrement
- Shows conn → actor communication pattern

## Connection Handling

### Keep-Alive vs. Close

**One-Shot Requests** (Layer 2: `HttpTransport.request`):
- Adds `Connection: close` header
- Opens connection → sends request → receives response → closes
- Each request is independent

**Keep-Alive Requests, Layer 2** (`HttpTransport.connect` + `HttpTransport.request_on(s, req)`):
- Caller manages the `Socket`'s lifecycle
- Multiple requests on same connection
- Caller responsible for closing with `Socket.close(s)`

**Keep-Alive Requests, Layer 3** (`HttpClient.with_connection` + `HttpClient.request_on(conn, req)`):
- The callback holds an affine `Connection`; each `request_on` uses it up and returns
  `(conn, result)`. Reusing an old `conn` is a compile error (`linear_used_twice`)
- When a request fails and the transport reconnects (up to the client's `max_retries`), the
  returned `conn` holds the new socket, so the requests after it reuse it
- `with_connection` closes the socket it opened when the callback returns. A socket opened
  by a reconnect is closed when its `conn` is dropped (at once when compiled, at a later
  garbage collection in the interpreter) or by `HttpClient.close(conn)`

### Server Connection Management

**Default (event loop, `march_http_evloop.c`)**:
- One event-loop thread per core, each with its own `SO_REUSEPORT` listener and kqueue/epoll instance
- Non-blocking accept + read; complete requests are detected by the I/O state machine (`march_http_io.c`)
- Keep-alive connections are kept registered in the event loop and serve multiple requests (`march_detect_keep_alive_simd`)

**Fallback (thread-per-connection, `march_http.c`)**:
- A worker handles a connection off a bounded work queue, runs the pipeline, sends the response
- Used only when the event loop is not compiled in

**Pipeline Halting**:
- Pipeline stops at first plug that halts the connection
- `send_resp()` automatically halts
- Allows early exit without processing remaining plugs

## Known Limitations

1. **HTTP/2 is server-only**: the client speaks HTTP/1.1, and the server offers HTTP/2 only when asked (`HttpServer.http2`), on the event-loop server; HTTP/3 likewise (`HttpServer.http3`)
2. **WebSocket Frame Size**: Limited to 16MB per frame
3. **No Trailers**: HTTP/1.1 trailers not supported
4. **No Proxy Support**: No CONNECT method or proxy-related handling
5. **HTTPS server: one certificate, one server per process**: no SNI-based certificate selection, no client certificates (mTLS), and one HTTPS `listen` per process (see "HTTPS" above)

## Future Enhancements

- HTTP/2 in the client
- WebSocket compression (HTTP compression via `march_compress.c` already exists)
- Request body streaming in server

## Source File Reference

| File | Purpose | Lines |
|------|---------|-------|
| `stdlib/http.march` | Layer 1: Types and URL parsing | 1-339 |
| `stdlib/http_transport.march` | Layer 2: TCP and HTTP exchange | 1-181 |
| `stdlib/http_client.march` | Layer 3: Composable client pipeline | 1-441 |
| `stdlib/http_server.march` | Server with Plug middleware | 1-234 |
| `stdlib/http_static.march` | `HttpStatic`: the static-file plug | - |
| `stdlib/http_compress.march` | `HttpCompress`: the response-compression plug | - |
| `stdlib/websocket.march` | WebSocket frame types and API | 1-53 |
| `stdlib/tls.march` | `Tls` module: `Tls.connect`, `Tls.https_get` | 1- |
| `runtime/march_http.c` | TCP, request reception, fallback thread-per-conn loop, keep-alive detection | none |
| `runtime/march_http_evloop.c` | Default event-loop server (kqueue/epoll) | none |
| `runtime/march_http_parse_simd.c` | SIMD HTTP/1.x request parser | none |
| `runtime/march_http_io.c` | Non-blocking I/O state machines | none |
| `runtime/march_http_response.c` | Zero-copy HTTP/1.1 response builder | none |
| `runtime/march_tls.c` | OpenSSL TLS (`march_tls_connect`/`accept`) | none |
| `runtime/march_http.h` | C API declarations | none |
| `runtime/sha1.c` | SHA-1 for WebSocket handshake | 1-72 |
| `runtime/base64.c` | Base64 for WebSocket | 1-50 |
| `lib/tir/llvm_emit.ml` | LLVM code generation | 268-279, 1432-1443 |
| `lib/eval/eval.ml` | Interpreter HTTP builtins | 1868-2247 |
| `test/test_http_native.sh` | E2E HTTP server test | 1-45 |
| `examples/http_hello.march` | Simple server example | 1-18 |
| `examples/http_requests.march` | Client usage example | 1-86 |
| `examples/http_streaming.march` | Streaming patterns | 1-68 |
| `examples/counter_server.march` | Actor + HTTP integration | 1-84 |
| `bench/http_get.march` | HTTP performance benchmark | - |
| `bench/http_get_close.march` | Single-request pattern bench | - |
| `bench/http_get_keepalive.march` | Keep-alive bench | - |

## Data Flow Diagrams

### Client Request (Layer 3)

```
HttpClient.run()
  ├─ run_request_steps()      [transform request]
  ├─ HttpTransport.request()
  │  ├─ tcp_connect()          [march_tcp_connect via C]
  │  ├─ http_serialize_request()
  │  ├─ tcp_send_all()         [march_tcp_send_all via C]
  │  ├─ tcp_recv_all()         [march_tcp_recv_all via C]
  │  ├─ http_parse_response()
  │  └─ tcp_close()
  ├─ handle_redirects()        [follow Location headers]
  ├─ run_response_steps()      [transform response]
  └─ run_error_steps()         [recovery]
```

### Server Request (HTTP)

```
march_http_server_listen()
  └─ march_evloop_server_listen()   [default: kqueue/epoll, one thread per core]
     └─ [event-loop thread]
        ├─ accept() (non-blocking)
        ├─ march_recv_nonblocking()        [march_http_io.c]
        ├─ SIMD parse                       [march_http_parse_simd.c]
        ├─ [build Conn]
        ├─ [call pipeline closure]
        ├─ [extract Conn fields]
        ├─ response builder                 [march_http_response.c]
        ├─ write()
        └─ keep-alive? re-arm : close(fd)   [march_detect_keep_alive_simd]
```
(Fallback path in `march_http.c` uses a thread per connection off a bounded work queue.)

### WebSocket Upgrade

```
HTTP server connection_thread()
  ├─ [receive HTTP request]
  ├─ [check upgrade field: tag=1]
  ├─ march_ws_handshake()
  │  ├─ sha1() [key + magic]
  │  ├─ base64_encode()
  │  └─ send() [HTTP 101]
  ├─ [call WsSocket handler]
  │  ├─ march_ws_recv()     [read frames]
  │  ├─ march_ws_send()     [write frames]
  │  └─ march_ws_select()   [multiplex fd + actor pipe]
  └─ close(fd)
```

## Integration Points

### With Perceus Reference Counting

Pipeline closures in HTTP server use Perceus protocol:
- `march_incrc()` increments RC before each call
- Closures captured variables are incrc'd too
- Decrement happens on return from closure
- Critical for sharing pipeline across threads

### With Actor System

WebSocket can multiplex on actor notification pipes:
- `ws_select()` accepts optional pipe fd
- Unblocks on either WebSocket data or pipe notification
- Allows WebSocket handler to interact with spawned actors

### With Threads

The default event-loop server uses a fixed set of threads (one per core), each draining its own kqueue/epoll; connection count is bounded by fd limits, not by thread count. The fallback thread-per-connection path uses a bounded work queue. The pipeline closure is shared (reference-counted) across threads in both modes.
