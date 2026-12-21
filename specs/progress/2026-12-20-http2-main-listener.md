# HTTP/2 on the server's own port: `HttpServer.protocols` and `http2`

Plan: Part 2, track 2A of `specs/plans/http2-http3-udp-plan.md` (the step 5
leftover). Open work: `specs/todos/2026-12-14-http2-server.md`. Needed by
Bastion's server options (track 2B, B2).

## What a user sees

`HttpServer.protocols(server, ps)` sets what the server's own port speaks
(default `[Http1]`); `HttpServer.http2(server)` is `[Http2, Http1]`. With
`tls`, ALPN offers `h2` then `http/1.1` on the main port, so a browser gets
HTTP/2 and an HTTP/1.1-only client (WebSocket upgrades) still works. On a
cleartext main port it adds h2c with prior knowledge. `listen` refuses an
empty list; the thread-pool server and the interpreter refuse `Http2` there
as for an `Http2` listener.

## How

- `ServerOpts` gains a ninth field, the main port's protocol list.
  `configure_runtime` packs it (`pack_protocols`) and hands it over with a new
  builtin, `http_server_set_main_protocols`, which sets
  `g_march_https.main_protos`. The event loop already read that field for the
  main listener's ALPN list and h2c sniffing; nothing set it before.
- The builtin's sites: `runtime/march_https.{c,h}`, `lib/tir/llvm_builtins.ml`
  (entry and `PDeclare`), `lib/tir/defun.ml`, `lib/caps/cap_ops.ml`,
  `lib/caps/cap_symbols.ml`, `lib/refinecheck/cap_infer.ml`,
  `lib/typecheck/typecheck_builtins.ml` (type and capability),
  `lib/eval/eval_builtins.ml` (a list with `Http2` is an error under the
  interpreter), and the preamble golden in `test/test_codegen.ml`.
- The plan's sketch had `http2` panic on a cleartext main port; it doesn't,
  since there it means h2c beside HTTP/1.1, which is harmless.

## Tests

`test/test_https_native.ml`: the `h2` case's main port is TLS with `http2()`;
curl negotiates HTTP/2 there (two requests, one connection) and still gets
HTTP/1.1 with `--http1.1`. Run red first: with the builtin a no-op in the
runtime, the main-port check fails. `listener_refusals` gains
`protocols([])`, refused at startup with no port left open.
