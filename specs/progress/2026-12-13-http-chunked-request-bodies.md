# HTTP server: decode chunked request bodies

**Done 2026-12-13.** The compiled server (thread pool and event loop) and the interpreter's
server answered every `Transfer-Encoding` with 501. Clients that stream an upload, and the
HttpArena baseline profile, send `Transfer-Encoding: chunked`. Before the RFC 9112 hardening
(d329a3396), the compiled server ignored the header: the handler got an empty body, and the
chunk bytes stayed in the buffer and stalled the next request on the connection.

**Change.**
- `runtime/march_http_parse_simd.c`:
  - `check_framing` reads the Transfer-Encoding list (`transfer_codings`). Exactly `chunked`
    is decoded. A final coding that is not `chunked`, `chunked` twice, or an empty list gets
    400 (§6.3, §7.1). `chunked` behind other codings gets 501 (§6.1).
  - `march_http_parse_pipelined` validates a chunked body with `chunked_scan`, without
    writing to the buffer (the same bytes are parsed again after a probe):
    - hex sizes of at most 16 digits;
    - extensions skipped and checked for control characters;
    - trailer fields checked like header fields and dropped;
    - every line ends at CRLF, and a bare CR or LF is refused.

    The request carries `body_chunked`, the decoded `body_len` and `body_wire_len`.
    `march_http_body_copy` writes the decoded body.
- `runtime/march_http.c`: the Conn body and the `http_parse_request` builtin go through
  `march_http_body_string`, which decodes a chunked body into one March String.
- `lib/eval/eval_net.ml`: the same rules (`http_transfer_codings`,
  `http_decode_chunked`) for the interpreter's blocking and buffered paths.
- The size limit is unchanged: a chunked request is held in the buffer until it is complete,
  so a request past `march_http_max_request()` gets 413 like any other.

**Tests.**
- `test/test_http_simd.c`, 10 new groups:
  - decoding: extensions, trailers, every proper prefix incomplete;
  - pipelining: a chunked request followed by another, and a chunk that holds a request;
  - 17 malformed bodies;
  - 14 Transfer-Encoding values.
- `test/test_http1_rfc9112.ml`: §7.1 cases on all three servers (decode, empty, extensions,
  trailers, the request after a chunked one, bad size, data longer than its size, a bare
  LF, a 17-digit size, a bad trailer). The old "chunked gets 501" cases are now
  `gzip, chunked` → 501 and `chunked, gzip` → 400.
