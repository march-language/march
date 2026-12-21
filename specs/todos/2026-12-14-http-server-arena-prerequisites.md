`[P2]` HttpServer: gaps that block an HTTP Arena entry (most are plain HTTP/1.1)

Found while planning the HTTP Arena submission (Part 2, track 2C, table "Server
gaps that block an entry" in `specs/plans/http2-http3-udp-plan.md`, which has
the evidence for each). An independent review confirmed several by reading the
code; none has been reproduced by running the server, so each needs a failing
test first.

- Done on main: P1 chunked request bodies (`9c919ff29`), P3 loop threads follow
  CPU pinning (`7ec0799dc`), P11 `400` on a malformed request (`d329a3396`).
- Done with the HTTP/2 codec work: P6, the listen backlog is now 65535 (clamped
  by the kernel's `somaxconn`); not yet measured on Linux.
- Covered: P7. Arena's own validator, which splits requests at every offset,
  passes on the `bastion-httparena` entry; a local regression test is still worth
  adding.
- Done: P2, `HttpServer.listener` gives one process up to 8 extra ports, each
  `Cleartext` or `Tls` with its own protocol list (event-loop server only).
- P4: no stdlib plug that applies `Compress.best_encoding` to a response.
- P5: no stdlib static-file plug; the plan's decision is to move Bastion's down.
- P12: listeners are IPv4-only.
- Done 2026-12-21: P9 and P13. `Json.parse` rejects all 188 JSONTestSuite `n_` documents and
  round-trips every in-contract `y_` one; `examples/http_arena.march` serves `json`, `echo-ws` and
  `async`, checked by `test/test_http_arena.sh` (see
  `specs/progress/2026-12-21-http-arena-json-ws-async.md`).
- P8, P10: unverified or unmeasured: binary-safe bodies through March code, and idle CPU and
  per-connection memory.

Split an item into its own todo file when work on it starts.
