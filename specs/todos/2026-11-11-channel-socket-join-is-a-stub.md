`[P2]` ChannelSocket: phx_join spawns no channel, connect_fn is never called, replies go to pid 0 (2026-11-11)

`route_msg` handles `phx_join` by registering the transport pid itself as the channel pid: no channel process is spawned, the handler named by the route is never looked up, and no join reply is sent. The `connect_fn` stored by `make_config` is never called anywhere, so the documented authentication hook does not run. `ws_loop` passes `0` as `transport_pid`, so heartbeat replies and error pushes are cast to pid 0 and never reach the client. The module comments say so, but the endpoint cannot serve a Phoenix client. The second and third points are by source reading only.

Repro:
```march
mod A do
needs IO.Console
fn main(_c : Cap(IO.Console)) do
  let routes = [Channel.channel_route("room:*", "RoomChannel")]
  let cfg = ChannelSocket.make_config("/socket", routes, fn (p, s) -> Ok(s))
  let join = Channel.make_msg("1", "1", "room:lobby", "phx_join", "{}")
  -- transport pid 999; a spawned channel process would have a different pid
  let ac = ChannelSocket.route_msg(ChannelSocket.empty_channels(), join, routes, cfg, 999)
  println("channel pid registered for room:lobby after phx_join: " ++ to_string(ChannelSocket.lookup_channel(ac, "room:lobby")))
end
end
```

Expected: a pid other than the transport pid (a spawned channel), a join reply, `connect_fn` consulted.

Actual (interpreted / compiled): `Some(999)`, the transport pid passed in (interpreted).

Source: `route_msg`, `ws_loop`, `make_config` in `stdlib/channel_socket.march`.

Found by the 2026-10-18 doc sweep; re-verified 2026-11-11 on a7110f95f.

## Re-checked 2026-12-16: worse than filed

Run against a real compiled server. The casts to pid 0 do not "never reach the client": they kill
the server process. That is filed on its own as
2026-12-16-channel-socket-client-frame-kills-compiled-server.md and should be fixed first. Also
found: the heartbeat arm matches `"phx_heartbeat"`, but Phoenix sends `"heartbeat"` on topic
`"phoenix"`; the V2 array serializer (phoenix.js's default) is missing; a join failure sends
`phx_error` where the protocol wants `phx_reply` with status `error`. `connect_fn` never called and
`ws_loop` passing 0 are now confirmed by running.

The repro above no longer compiles: `main` must be `fn main() needs IO.Console do`. With that it
prints `Some(999)` interpreted and compiled.

A route cannot resolve its handler by string (`spawn` needs a literal actor name), so the fix
changes `channel_route` to carry a handler value. Not blocked on
2026-11-11-websocket-select-actormsg-and-continuation-frames.md: a channel actor writes with
`WebSocket.send_queued`; a prototype ran compiled end to end. Plan:
specs/plans/2026-12-16-large-unblocked-bugs-plan.md, section 4.
