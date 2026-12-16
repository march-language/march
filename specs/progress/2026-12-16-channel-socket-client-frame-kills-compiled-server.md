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

## Fixed 2026-12-16

`route_msg(active, msg, routes)` is now pure: it returns `(active, replies)` and sends nothing.
`ws_loop` writes the replies on the socket with `WebSocket.send_frame`. `send_leave_all` and
every `actor_cast` are gone from `stdlib/channel_socket.march`.

Replies, each a `phx_reply` carrying the request's `ref` and `join_ref`:

- `heartbeat` on topic `phoenix`: status `ok`. (`phx_heartbeat` is no longer special.)
- `phx_join`: status `error`, reason `unmatched topic` with no route and
  `channel processes are not available` with one. Nothing is registered, so the transport pid
  is no longer recorded as the channel.
- `phx_leave`: for a registered topic, `ok` then `phx_close`; otherwise `error`.
- any other event: status `error` (it was a `phx_error` push).

Breaking: `route_msg` lost its `cfg` and `transport_pid` arguments and changed its result.

Tests: `test/test_channel_socket.sh` runs the frames in the table above, plus a leave on an
unjoined topic and a garbage frame, against a compiled `test/native/channel_socket_frames.march`
on the event loop and on the thread pool (CI: a step in the job that runs the other `ws://`
scripts). Before the fix five of the six cases ended with the server at exit 139.
`test/stdlib/test_channel_socket.march` has seven `route_msg` cases.

Left open: the join itself (`specs/todos/2026-11-11-channel-socket-join-is-a-stub.md`) and
`actor_cast`'s type (`specs/todos/2026-12-16-actor-cast-accepts-non-pid.md`), which still
breaks Channel, ChannelServer, PubSub and Presence senders.
