# HTTP Arena `json`, `echo-ws` and `async` (P9, P13)

Done 2026-12-21. Items P9 and P13 of the 2C table in
`specs/plans/http2-http3-udp-plan.md` ("Server gaps that block an entry"), which
are what Phase A of the Arena submission still needed from March.

## The contracts (from Arena's docs and validator scripts)

- `json`: `POST /json?k=K`. Every array, at every depth, reversed and then rotated
  right by `K mod n` (`scripts/json_bodies.py`'s `transform`). Values keep their type:
  integers within ±(2^53−1) stay integers, non-integers keep a fraction, strings are
  decoded. 32 levels, 1 MiB bodies, a 4xx for malformed JSON (two hand-made cases and
  JSONTestSuite's 188 `n_` documents).
- `echo-ws`: `/ws`. A plain GET gets a 4xx (the validator also accepts a closed
  connection; the docs ask for 400 or 426). Text and binary echo with their opcode,
  five back to back in order, Pong for Ping, and a Close answered with Close(1000).
- `async`: `GET /delay/MS`, `text/plain`, body MS, never before MS ms (the validator
  may allow 10% slack; the docs say "at least"). 32 overlapping in validation; 32,000
  connections at a flat 10 ms in the benchmark.

## What was already right

- `Json.parse` is strict. Run over JSONTestSuite (a shallow clone; the files were
  read only), it refused all 188 `n_` documents and round-tripped all 75 `y_`
  documents inside Arena's contract through the transform, at `k = 1` and
  `k = 987654321`, compared with Python's reading of Arena's reference, types kept.
  `json_number_string` already writes an integral Float in Int range as an integer,
  so 2^53−1 comes back exact. 21 of the 35 `i_` documents are accepted.
- The request limit is 32 MiB, so a 1 MiB body needs no setting.
- A handler that calls `sleep_ms` parks its green thread (event-loop server: the
  hosted batch leaves the loop at its first park). At 1000 connections `/delay/10`
  ran at the same rate as `/delay/0` (~27k requests/s, the laptop's loopback
  ceiling); 8000 concurrent `/delay/300` were all answered.

## What was wrong, and fixed

1. **A GET to a WebSocket route without `Sec-WebSocket-Key` got no answer.** All
   three compiled upgrade paths (`runtime/march_http_evloop.c`, and the per-connection
   and pool paths in `runtime/march_http.c`) closed the connection; the interpreter
   (`lib/eval/eval_net.ml`) answered 400. They now send the server's 400 and close.
   `WebSocket.upgrade` itself still checks nothing: `HttpServer.test_conn` requests
   without headers rely on it, in doctests and in other repos.
2. **`sleep_ms(n)` could end up to 1 ms early.** `march_now_ms` truncates, so the
   deadline `now + n` could be reached after `n − 0.9` ms; one in four random
   `/delay/10..90` requests on the thread-pool server came back early. The deadline is
   now `now + n + 1` (`runtime/march_scheduler.c`), so a sleep is at least `n` ms.

## Tests

`test/test_http_arena.sh` (CI, conformance job) compiles `examples/http_arena.march`
and runs `test/http_arena_client.py` against it in the four server modes (event loop
and thread pool, WebSocket handlers on green threads and on OS threads). Against
main's runtime, the `GET /ws` check and the twenty-random-delays check both fail.

## Not done here

- The Arena entry itself (its Dockerfile and `meta.json` in the HttpArena repo) and
  running Arena's own validator: the submission todo
  (`specs/todos/2026-12-14-http-arena-submission.md`).
- Measuring 32,000 parked delays: on this laptop `wrk` and the server share the CPUs
  and connection set-up dominates past ~8000 connections. P10 measures on the
  benchmark machine.
- The `json-comp` profile is a different endpoint (`GET /json/{count}?m=`) over
  `data/dataset.json`; it needs the Phase B work.
