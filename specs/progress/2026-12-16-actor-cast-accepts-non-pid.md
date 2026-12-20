`[P2]` `actor_cast` typechecks with a non-Pid first argument and dereferences it compiled (2026-12-16)

`actor_cast` is typed `a -> b -> Unit` (`lib/typecheck/typecheck_builtins.ml:1546`), so an Int
"pid" typechecks. Interpreted it is a runtime error; compiled the Int is used as a pointer.
`PubSub.broadcast_to([7], None, "e", "{}")` gives SIGBUS compiled and a runtime error interpreted
(run on e591fe34f). `actor_cast(7, Some(1))` in user code typechecks and fails at run time
interpreted (compiled not run).

A real `Pid` cannot be passed to the stdlib callers instead: they store pids as Int
(`ChannelSocket.ActiveChannels` is `Map(String, Int)`; `route_msg(..., spawn(Tr))` is a type
error). So every sender that casts to a stored Int pid is unusable in both modes:
`Channel.push` / `broadcast` / `broadcast_from` (`stdlib/channel.march:267,279,293`),
`ChannelServer.apply_result` / `handle_broadcast*` (`stdlib/channel_server.march:221,248,265`),
`PubSub.broadcast_to` (`stdlib/pubsub.march:311`), `Presence.track` / `untrack*`
(`stdlib/presence.march:398,416,455`).

## Fix

Type the first argument `Pid(a)` (or make `actor_cast` stdlib-only), and move the stdlib callers
to the existing convention for a stored Int pid: `send(pid_of_int(n), Msg)` with actor-declared
messages (`stdlib/cluster_node.march:1783-1792`); `pid_of_int` on an unknown index resolves to a
safe dead sentinel. That is PR 5 of section 4 in
specs/plans/2026-12-16-large-unblocked-bugs-plan.md. The remotely reachable case is fixed:
specs/progress/2026-12-16-channel-socket-client-frame-kills-compiled-server.md.

## Fixed 2026-12-20

`actor_cast` is typed `Pid(a) -> b -> Unit` (`lib/typecheck/typecheck_builtins.ml`), and
`Actor.cast` annotates its target `Pid(a)` so a module reaching it through the registry sees
the same. An `Int` target is a `type_mismatch` at the call.

Every stdlib caller that cast a stored `Int` pid now sends with `send(pid_of_int(n), Msg)`:
`Channel.broadcast` / `broadcast_from`, `ChannelServer.apply_result` / `handle_broadcast` /
`handle_broadcast_from`, `PubSub.broadcast_to` / `subscribe_in_shard` /
`unsubscribe_in_shard` / `broadcast_in_shard`, `Presence.track` / `untrack` /
`untrack_with_state`. An unknown index resolves to the dead sentinel and the send returns
`None`; a live actor with no handler for the message drops it (the dispatch default arm).
Each returns `()` as before.

`Channel.push` now calls `ChannelSocket.push` on the socket's channel pid. A socket made by
`ChannelProc` carries transport pid 0, so the old cast to the transport pid crashed a compiled
server from inside any `handle_in` that pushed.

Not done here (plan section 4, PR 5): the messages these senders build (`ChannelMailbox`,
`PubSubMsg`, `BroadcastMsg`) are plain types, and no stdlib actor handles them, so a broadcast
or a presence diff still reaches nobody. Filed as
`specs/todos/2026-12-20-pubsub-presence-on-real-sends.md`.

Tests:
- `test/errors/type_mismatch_64` (`actor_cast(7, _)`) and `type_mismatch_65`
  (`Actor.cast(pid_to_int(pid), _)`): both were accepted before.
- `test/native/channel_senders_int_pid` (both backends): every sender above with dead,
  unknown and live `Int` pids, then a live actor still answers. Before the fix the cast to
  `7` was `fatal SIGSEGV` compiled and a run-time error interpreted.
- `test/test_channel_socket.sh` case (m): a handler's `Channel.push` reaches its client.
