# HttpServer.max_request_bytes: a configurable request size cap, enforced from the headers

**Problem.** Both HTTP servers buffered every request in full before any plug
ran, and the only limit was a hard-coded 32 MiB (`MAX_REQ_SIZE` in
`runtime/march_http.c`, `CONN_READ_BUF_MAX` in `runtime/march_http_io.h`).
The check ran only once the buffer was full, so an anonymous client could make
the server hold 32 MiB per connection on any route, before authentication.
forgepm (700 MB `MemoryMax`) could be OOM-killed by about 22 concurrent
uploads, and its own 10 MiB publish limit (a `Content-Length` check in a plug)
could not help because the runtime had buffered the body first.

**Fix.**
- `march_http_max_request()` (`runtime/march_https.c`): the cap both servers
  read. `MARCH_HTTP_MAX_REQUEST_BYTES` (positive integer, read once) overrides
  `g_march_https.max_request`, which the new builtin
  `http_server_set_max_request` sets (default 32 MiB, unchanged).
- `march_http_request_over_cap(buf, len, max)` (`runtime/march_http_io.c`):
  for an incomplete front request, 1 when it holds `max` bytes already or its
  headers are in and header bytes + `Content-Length` (saturating) pass `max`.
- Event loop: `march_recv_nonblocking` returns the new `IO_TOO_LARGE` after a
  read whose request cannot fit, and at the buffer cap (TLS path too);
  `handle_read` answers it with `reject_too_large` (one best-effort 413, then
  close) and also checks a pipelined request left behind a served batch.
  Before, the event loop closed silently at the cap.
- Pool: `connection_thread` checks once per request when the headers complete,
  and when the buffer holds `max` bytes; `pconn_send_413` answers on plain and
  TLS connections (the old 413 was skipped over TLS).
- Memory: the event loop frees a grown read buffer when it is empty and in
  `conn_state_free` (the free list used to keep every buffer at its largest
  size for the thread's life); the pool shrinks back to 64 KB between requests.
- Stdlib: `HttpServer.max_request_bytes(server, n)` (a ninth `ServerOpts`
  field), applied in `configure_runtime`; panics on `n < 1`. The interpreter
  builtin is a no-op, like `max_connections`.

**Builtin sites**: `lib/typecheck/typecheck_builtins.ml` (type + cap),
`lib/tir/llvm_builtins.ml` (entry + PDeclare), `lib/tir/defun.ml`,
`lib/caps/cap_ops.ml`, `lib/caps/cap_symbols.ml`, `lib/refinecheck/cap_infer.ml`,
`lib/eval/eval_builtins.ml`, `test/test_codegen.ml` (preamble golden).

**Tests.** `test/test_http_native.ml` `run_size_cap_e2e`, five cases: thread
pool and event loop with `max_request_bytes(100000)` (a request of exactly
100000 bytes served with its whole body; 100001 and 6.4 MB refused with 413
from the headers alone, no body sent; an unterminated 100000-byte header
section refused; the server still serves afterwards), the env override at
20000 (below the 64 KB initial buffer), and the 32 MiB default in both modes
(a 32 MiB request served, one byte more refused). Proven red: with the
Content-Length check disabled, the event-loop case fails waiting for the 413
until the server's 30 s body timeout closes the connection.

**Left out**: a global budget on bytes buffered across connections (see
`specs/features/http-and-networking.md`, "Request size limit", for why).
