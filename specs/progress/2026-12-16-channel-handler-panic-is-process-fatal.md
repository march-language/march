`[P2]` A panic in a channel callback ends the whole server (2026-12-16)

A `Channel.handler` callback runs in a `ChannelSocket.ChannelProc` actor. The actor is not
supervised, and an unsupervised actor's panic is process-fatal, so one client that reaches a
panicking `handle_in` takes down every connection.

Repro (compiled, by running a prototype of the channel process on 2026-12-16): a server whose
`handle_in` calls `panic("handler panic")` for event `boom`. A client joins and sends `boom`.

Expected: that channel ends (the client gets `error` on the topic) and the server keeps
serving.

Actual: the server prints `The program panicked: handler panic` and exits; the next connection
is refused.

Source: `runtime/march_runtime.c`, the `has_supervisor` check around the actor handler call
(only a supervised child is crash-isolated). `ChannelProc` is started with a plain `spawn` in
`perform`, `stdlib/channel_socket.march`.

Fix direction: there is no way to start a supervised actor at run time from a value (supervisors
declare their children statically). Either the runtime isolates a crash in any actor that has a
monitor, or the stdlib gets a dynamic supervisor that `ChannelSocket` can start channel
processes under. Then the socket loop monitors each channel and sends `error` on a crash.

## Fixed 2026-12-20

Neither fix direction above was needed. `ChannelProc` (`stdlib/channel_socket.march`) runs
each callback under `__try_call_val`, the per-green-thread panic catcher (runtime
`march_catch`, which also unwinds code frames and authority), so a panic never reaches the
actor loop and the runtime's unsupervised-panic rule is unchanged:

- `handle_in` or `handle_info` panics: the client gets `error` on the topic (payload
  `{"reason":"crashed"}`; the request's `ref` for `handle_in`, `""` for `handle_info`), the
  channel process stops, and the socket loop's next message for the topic gets "unmatched
  topic" (it already treats a dead channel pid that way).
- `join` panics: the join is answered with reply "error", reason "crashed".
- `leave` panics: the channel closes as it would have.
- Each panic is logged with `Logger.error("channel <topic> crashed: <message>")`; the
  client is not told the message.

The leave callback does not run for a crashed channel: its state is whatever the panicking
callback left. Whatever that callback had allocated before the panic is not released (the
catcher skips its frames), as for any caught panic.

Test: `test/test_channel_socket.sh` case (n), on the event loop and the thread pool. A
handler panic ends only its channel, the log line appears, another topic on the same
connection keeps working, and a panicking join gets error "crashed". Before the fix the
server exited 1 at the first `boom`.
