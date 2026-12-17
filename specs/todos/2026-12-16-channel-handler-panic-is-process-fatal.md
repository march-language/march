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
