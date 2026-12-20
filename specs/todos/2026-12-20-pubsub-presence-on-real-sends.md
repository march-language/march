`[P3]` Channel broadcasts, PubSub and Presence reach nobody on the live socket (2026-12-20)

Left over from `specs/progress/2026-12-16-actor-cast-accepts-non-pid.md`. The senders no
longer crash: they `send(pid_of_int(n), _)` a `Channel.ChannelMailbox`, `PubSubMsg` or
`BroadcastMsg` value. But those are plain types, not actor messages, and no stdlib actor
handles them. `ChannelProc` (`stdlib/channel_socket.march`) drops them in its dispatch default
arm, and `ChannelSocket` starts no PubSub shard. So `Channel.broadcast`,
`Channel.broadcast_from`, `Presence.track` / `untrack*` and the `PubSub.*_in_shard` helpers do
nothing on a server built with `ChannelSocket.plug_for`.

Fix direction: plan `specs/plans/2026-12-16-large-unblocked-bugs-plan.md`, section 4, PR 5. A
stdlib-owned shard actor with declared messages, started by the socket config; `ChannelProc`
subscribes on join and unsubscribes on leave and gets a handler that writes a broadcast to its
client; remove `Channel.ChannelMailbox` and the legacy `ChannelServer` loop helpers that cast
to a transport pid.

Done when: two clients joined on one topic each receive a `Channel.broadcast` from either,
`broadcast_from` skips the sender, and a presence diff reaches both, in
`test/test_channel_socket.sh`.
