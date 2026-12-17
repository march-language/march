`[P2]` ChannelSocket: a join starts a channel process (2026-12-16)

Part of specs/todos/2026-11-11-channel-socket-join-is-a-stub.md (PR 1 and PR 2 of section 4 in
specs/plans/2026-12-16-large-unblocked-bugs-plan.md). The todo stays open for what is listed at
the end.

## What landed

- `Channel.handler(join, handle_in, handle_info, leave)` builds a `ChannelHandler`. The state
  type is erased when the handler is built: a running channel is a
  `ChanStep(ChanEvent -> HandleResult(ChanStep))`, so one route list holds channels with
  different state types. `Channel.start` and `Channel.step` are the pure core.
- `Channel.channel_route(pattern, name, handler)` carries the handler value. The two-argument
  form is gone: a name could never be resolved to code (`spawn` needs a literal actor name).
- `ChannelSocket.ChannelProc`, a stdlib actor, one per joined topic on a connection. It holds
  the `WsSocket` and the step and writes with `WebSocket.send_queued`, so everything sent for a
  topic leaves in the order it was produced. A peer whose send queue is full is aborted (1013).
- The join callback runs inside the channel process, not in the socket loop. That gives the
  callback a socket whose `channel_pid` is real, and makes the join reply the first thing the
  process writes. A refused join stops the process; the socket loop finds out when its next
  `send` returns `None`, answers "unmatched topic" and deregisters the topic.
- `ChannelSocket.route_msg` stays pure and now returns a `SocketAction` (`SendMsgs`,
  `StartChannel`, `Forward`) that the socket loop carries out.
- Leave: `reply` ok then `close`. A second join on a joined topic closes the first
  channel (leave reason "rejoin"). A `Stop` from a callback sends `close`. A closed socket,
  with or without a Close frame, runs `leave("disconnect")` on every joined channel.
- `ChannelSocket.push`, `info` and `close` send to a channel process by pid.

## Tests

- `test/test_channel_socket.sh`: twelve cases against a compiled server, on the event loop and
  the thread pool. Checked to fail when the fixture's handler stops carrying its state.
- `test/stdlib/test_channel.march` (handler core) and `test/stdlib/test_channel_socket.march`
  (routing decisions), interpreted and compiled.
- 4,300 join-and-disconnect connections against one server, half closed without a Close frame:
  every leave callback ran. Resident memory grew by about 130 bytes per join (9.2 MB to 9.8 MB);
  the same churn with heartbeats only stayed flat. Not investigated.

## Design choices that differ from the plan

- The plan had the socket loop run `join` and spawn afterwards. Running it in the process was
  chosen for the two reasons above.
- The plan's PR 1 also deleted the helpers that rely on `self()` and `actor_cast`
  (`Channel.push`, `Channel.broadcast`, `Channel.broadcast_from`, and `ChannelServer.do_join`,
  `do_leave`, `apply_result`, `handle_broadcast`, `handle_broadcast_from`). They are still there
  and still do not work with a `ChannelSocket` channel. They go when PubSub moves to real sends
  (PR 5), which is what replaces them.

## Still open (in the todo)

`connect_fn` is never called; the V2 array serializer; PubSub and Presence on real sends; the
interpreter does not run the live path.
