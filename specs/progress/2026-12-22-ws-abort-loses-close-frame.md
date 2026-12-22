# `[P2]` `WebSocket.abort` could lose its Close frame to the server's teardown (2026-12-22)

Seen in CI (`test/test_ws_abort.sh`, mode `pool-os`, case (e)): `abort` returned `true` and the
peer got EOF instead of `Close(4000, "app")`. The bug is as old as `abort`.

`march_ws_abort` (`runtime/march_http.c`) set the box's CLOSED bit first
(`march_handle_close_hold`) and took the send queue's mutex after. A handler that then saw CLOSED,
or returned for any other reason, sent the server into `march_ws_sock_done`, whose
`march_handle_close_drain` found abort's use in flight and shut the socket down to wake it.
abort's `send` came second and failed with EPIPE.

## Fix

Both sides now close the box under the queue mutex:

- **abort** enters the box as an ordinary use, takes the mutex, and only then sets CLOSED. If the
  box is closed already it leaves and returns 0. Otherwise it writes the frame, shuts the socket
  down and cancels the fd waits before it lets the mutex go. It reads the queue pointer only once
  it is in, since a teardown whose drain finished drops the queue.
- **`march_ws_sock_done`** sets CLOSED under the mutex too (`ws_sendq_close_box`), before the
  drain. Only waiting for the mutex there would leave a gap: a teardown past the wait and not yet
  in the drain, an abort that closes the box in between, and the drain's shutdown again ahead of
  the frame. With both under the mutex, whichever closes first has the socket to itself.

Every holder of the mutex makes only non-blocking writes, so the teardown never waits for the
peer. `ws_sendq.torn_down` is gone: an abort that owns the close cannot meet a torn-down queue,
because the teardown closes the box first.

Unchanged: one winner among racing aborts, a drain that times out on a stalled abort (it finds the
box closed and touches neither the descriptor nor a connection that reused the number), `wss://`
(the frame is encrypted under the same mutex), and a socket with no queue, which has no frame to
lose.

## Test

`test/native/ws_abort_race.{march,c}` holds each window open with `march_ws_abort_test_hook`:

| Window | Before | After |
|---|---|---|
| abort has closed the box, handler returns | abort 1, peer gets EOF | abort 1, peer gets `Close(4000, "app")` |
| abort has entered, handler returns | (abort 0, nothing sent) | same |
| abort stalls past the drain's 2 s, the descriptor number is reused | (abort 0) | same, and the new connection works |

Then 300 sockets with 8 aborts each racing the teardown, no window held.
