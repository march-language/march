`[P3]` Compiled `HttpServer.spawn_n(server, n)` does not stop after n requests, and signals ready before it binds (2026-11-23)

From reading the source; not run.

`march_http_server_spawn_n` (runtime/march_http.c, about line 2996) forks a child that calls
`march_http_server_listen` and never returns. The counters meant to stop it,
`g_spawn_n_target` and `g_spawn_n_served`, are written at lines 3027-3028 and read nowhere, and
`spawn_n_server_thread` is an empty stub. The doc string says the server "handles n requests and
then exits"; the code's own comment says the test is expected to kill the child. So
`HttpServer.wait_for(h)` after n requests would block until something else kills the child. The
interpreter's implementation does count.

Second defect in the same function: the child writes the "ready" byte to the pipe before
`march_http_server_listen` has bound the port, so the parent can return and connect before the
listener exists.

Fix: count requests in the child and exit after the n-th response is written; write the ready
byte after `bind` and `listen` succeed. Do it in the same change as
2026-11-13-http-server-spawn-n-handle-int.md and
2026-11-11-http-server-spawn-n-no-release-conn.md, which edit the same function and builtin
signature. Test: a compiled test that serves n requests and then `wait_for` returns.

Found 2026-11-23 while reading the handle code for
specs/plans/2026-11-23-pre-1.0-bug-first-plan.md (unit U6).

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
