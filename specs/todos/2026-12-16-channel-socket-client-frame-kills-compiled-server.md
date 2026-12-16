`[P1]` One client frame kills a compiled server that mounts `ChannelSocket.plug_for` (2026-12-16)

Found while planning `2026-11-11-channel-socket-join-is-a-stub.md`. `ws_loop` passes `0` as the
transport pid (`stdlib/channel_socket.march:362`), and every reply path does `actor_cast` to it.
Interpreted, that is a runtime error (`actor_cast: expected (Pid, message)`) and only the
connection drops. Compiled, the Int is dereferenced as a pointer: `fatal SIGSEGV addr=0x18`, and
the whole server process exits 139. No authentication is involved.

Run on e591fe34f against a compiled server with a raw websocket client, one frame each:

| Client action | Path | Result |
|---|---|---|
| Phoenix heartbeat (`topic: "phoenix"`, `event: "heartbeat"`) | the `_` arm's "not joined" push (`:290`) | server dead |
| `phx_join` on an unrouted topic | `:247` | server dead |
| `phx_join` on a routed topic, then any event | `:283`, cast to the registered pid 0 | server dead |
| `phx_join` on a routed topic, then disconnect | `send_leave_all` (`:382`) | server dead |
| garbage text; a V2 array frame | ignored | server alive |

The heartbeat reaches the `_` arm because the code matches `"phx_heartbeat"` (`:270`), which is
not the event Phoenix sends.

## Fix

`ws_loop` writes replies itself with `WebSocket.send_frame`; `route_msg` drops `transport_pid`
and returns the frames to send; match `"heartbeat"` on topic `"phoenix"`; until the real join
lands, `phx_join` answers `phx_reply` with status `error` and registers nothing; remove the cast
in `send_leave_all`. Regression test: each row above against a compiled server
(`test/test_ws_abort.sh` with `test/native/ws_abort.march` is the model).

This is PR 0 of section 4 in specs/plans/2026-12-16-large-unblocked-bugs-plan.md. The cause
underneath is 2026-12-16-actor-cast-accepts-non-pid.md.
