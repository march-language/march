`[P3]` `HttpServer.spawn_n` does not pass `release_conn`, so each request leaks its result `Conn` (2026-11-11)

`listen` passes `release_conn` to `http_server_listen` so the runtime deep-drops each handler result. `spawn_n` calls `http_server_spawn_n(port, n, mc, it, pipeline_fn)` with no releaser, and the runtime comment says it keeps the old behaviour: one leaked result per request. The path is the forked test server, which exits after `n` requests, so the leak is bounded; it matters for leak-checked test runs.

Repro: none that runs standalone; classified from the current source (see the pointer below).

Expected: the spawned server releases each result like `listen` does.

Actual (interpreted / compiled): by source reading only: runtime/march_http.c `march_http_server_spawn_n` ("No releaser: this test-only path has no March-side drop closure").

Source: `spawn_n`, stdlib/http_server.march.

Found by the 2026-10-18 doc sweep; re-verified 2026-11-11 on a7110f95f.

## Fixed (2026-12-14)

`HttpServer.spawn_n` passes `release_conn` to the runtime as a sixth
argument (`march_http_server_spawn_n(..., pipeline, release)`), and the child
hands it to `march_http_server_listen`, as `listen` does. The child counts
requests in `march_http_release_conn`, which every handler result passes
through once its response is written, on both the thread pool and the event
loop. After `n` it sets `g_http_shutdown`, the server stops the way it does on
SIGTERM, and the child exits, so `wait_for` returns. The "ready" byte now goes
out from inside the listen once the port is bound
(`march_http_signal_ready`), not before it; if the child cannot bind, the
parent reaps it and gets `-1`. The interpreter returns `-1` for a port in use
too, instead of an uncaught `Unix_error`.

Test: `test/test_http_native.ml`, the three `spawn_n` cases in "http server
(compiled, end-to-end)" (thread pool, event loop, interpreter). Each sends 8
requests whose bodies are the child's `live_allocs()` and needs "stopped"
after `wait_for`. Without the releaser the count grew 19, 35, 47 ... 107;
with it, it stays at 23. The opaque handle (2026-11-13
http-server-spawn-n-handle-int) is still open.
