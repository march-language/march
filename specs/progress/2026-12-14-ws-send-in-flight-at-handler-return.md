# Plain ws:// send still in flight when the handler returns can hit a reused fd (2026-11-11)

Ocap phase 2b, Task 5 review. After a WebSocket handler returns, the server closes
the `WsSocket`'s borrowed handle box (`march_ws_sock_done`, runtime/march_http.c) and
then closes the connection's fd. Closing the box refuses every NEW `recv` /
`send_frame` / `select`, but a task that is already inside `ws_send` / `ws_recv` at
that moment (it entered the box before the close) keeps using the descriptor number
after the server's `close(fd)`; if the OS has handed that number to another
connection, the frame goes to the wrong peer. wss:// is not affected: its value
names the TLS session, and the session registry refuses a closed session
(`march_ws_tls_teardown` waits for touching operations to finish).

Before Task 5 every late send hit this window; now only one already in flight does.

Fix: after `march_handle_close(box)`, the server waits for the box's in-flight count
to reach zero before closing the fd, waking a parked sender first (shutdown of the
plain fd, plus `march_sched_fdwait_cancel`). The wait must not block the scheduler
thread a parked green thread needs (park, or bound it). Test: a handler that spawns
a task looping `send_frame` and returns at once, with a second connection opened
right after; the second peer must never receive the first one's frames.

## Already fixed (closed 2026-12-14)

This landed on 2026-11-13 as part of the borrowed-box drain
(`specs/progress/2026-11-13-borrowed-box-close-drains.md`): `march_ws_sock_done`
calls `march_handle_close_drain(box, MARCH_BORROWED_DRAIN_MS)`, which closes
the box, wakes a parked use (`shutdown` plus the fd-wait cancel) and waits,
parked, for in-flight uses to leave before the server closes the fd. Its test
is `test_close_drain_waits_for_in_flight` in `test/test_handle.c`. This file
was left open by mistake; nothing changed in code to close it. The new
`test/test_http_native.ml` "a WebSocket kept past its handler is closed" cases
also cover the compiled servers from the outside.
