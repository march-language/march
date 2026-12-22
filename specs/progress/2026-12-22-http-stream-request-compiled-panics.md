# Compiled `HttpTransport.stream_request_on` always panicked (2026-12-22)

Against any server, a compiled

```march
HttpTransport.stream_request_on(s, req, fn chunk -> println(chunk))
```

sent the request, then panicked with "no pattern of this `match` matched" in
`HttpTransport.stream_send_on`. `HttpClient.stream_get` goes through the same function. The
interpreter worked.

**Cause.** `recv_headers_on` (`stdlib/http_transport.march`) matches the result of
`tcp_recv_http_headers` as `Ok((headers, content_length, is_chunked))`: the type in
`builtin_bindings`, and what the interpreter returned. `march_tcp_recv_http_headers`
(`runtime/march_http.c`) returned `Ok(String)`, so compiled code read a String as a tuple.

**How it got past the tests.** The result type is written twice. The codegen row
(`lib/tir/llvm_builtins.ml`) said `Result(String, String)`, truthfully, and nothing compared the two.
The one test that calls `stream_request_on` stops at the https refusal, before any read, and the
check that a `declare` matches the C prototype sees `ptr` for both types.

## Fixed

- **Runtime.** `march_tcp_recv_http_headers` returns the triple. It and `march_tcp_recv_chunked_frame`
  were rewritten: they park the green thread instead of blocking the scheduler thread, retry an
  interrupted read (a preemption signal read as a closed connection), and check what they read.
- **Interpreter.** The twin is `lib/eval/http_response_read.ml`, with the same results and errors.
- **Framing** (RFC 9112 section 6.3), wrong on one or both backends: header names in any case and
  without a space after the colon; `chunked` as the last of several codings; chunk extensions and
  trailers of any length; `Transfer-Encoding` over `Content-Length`; an invalid or contradictory
  `Content-Length`, a bad chunk size and a chunk longer than its size are errors (a bad size ended the
  body silently). One chunk may be 64 MiB at most, checked before anything is allocated.
- **No length and no chunks.** The body runs until the server closes. It asked for a read of -1 bytes:
  an out-of-memory error compiled, an exception interpreted.
- **No body** after HEAD, 1xx, 204 and 304. The read waited for one.
- **Early close** inside a `Content-Length` body is a `RecvError`. It returned `Ok` with a short body.
- **Leaks.** The value `on_chunk` returns is dropped, one per chunk. `http_serialize_request`,
  `http_parse_response`, `tcp_connect`, `tcp_connect_timeout`, `tls_client_ctx`, `tls_server_ctx`,
  `tls_connect` and `tls_write` only read their arguments but were classified as taking them, so
  every request, streamed or not, leaked its host, path, header list and raw response: 7 cells per
  `HttpTransport.request`. They are in `extern_borrow_table` now.

## The other builtins

`test_builtin_compiled_lowering` compares both result types for every builtin with a codegen row.
Besides this one it found:

- `ws_recv`, `ws_select`, `csv_open`, `csv_next_row`, `http_server_listen`: the C function returns what
  the typechecker says; the codegen row was stale. Rows corrected.
- `actor_cast` and `self` differ on purpose and are listed with the reason.
- The `Ptr(..)` rows (`vault_*`, `actor_whereis`, ...) are opaque cells to codegen.

Each `tcp_*`, `tls_*` and `http_*` C function was read against its type; no other mismatch.

`csv_open` and the `file_*` readers are still classified as taking their arguments and were not
audited here.

## Tests

- `test_codegen`, "streamed response (interp = compiled)": 22 responses from a server in the test
  process, the head and the chunk framing cut between arbitrary bytes, HEAD, and a callback that
  closes the socket (`Err(Closed)`). Same output on both backends.
- "streamed response, large body": 48 MiB in each framing. Peak memory grows by less than 16 MiB and
  fewer than 50 cells are left (it was one per chunk, holding the whole body).

Found on the way: `specs/progress/2026-12-22-discarded-closure-call-result-leaks.md`.
