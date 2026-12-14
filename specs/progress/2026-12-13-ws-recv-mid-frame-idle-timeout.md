# A WebSocket frame that stalls partway is abandoned

Fixed 2026-12-13, from a downstream bug report ("WebSocket.recv_exact has no
timeout once a frame has started arriving").

`recv_exact` / `ws_recv_exact_tls` (runtime/march_http.c) parked with
`march_sched_wait_fd(fd, 0, 0)`: no deadline. `WebSocket.select`'s timeout
bounds only the wait for a frame's first byte, after which it calls the same
reader, so one byte was enough to hold a handler (and its connection) forever.

Now every wait after a frame's first byte is bounded by an idle limit,
`MARCH_WS_FRAME_TIMEOUT_MS` (default 30000, read once): the deadline is reset
on progress, so a large frame on a slow link still arrives, while a peer that
stops sending is dropped and `recv` returns `Close(1001, "going away")`. The
wait for a frame's first byte stays unbounded (an idle connection between
frames is normal). The interpreter matches: `Ws_block` carries a deadline and
returns whether the fd became ready; `run_http_event_loop` resumes a parked
fiber whose deadline passed with `false` (`expire_ws`), and the no-loop
fallback selects with the remaining time.

Residual: a peer that sends one byte just inside every idle window still holds
its reader; bounding that needs a whole-frame deadline, which would also cut
off large frames on slow links.

Test: `test/test_ws_frame_limits.sh`, with the limit at 1 s: a frame with 3 of
10 payload bytes, and a header with 1 of 8 length bytes, are both closed after
~1 s (before: never, the check timed out at 6 s).
