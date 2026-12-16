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
