`[P3]` `Actor.call` accepts only messages with no arguments.

From a downstream report ("Actor.call only accepts messages that carry no
arguments"). The call protocol (stdlib/actor.march header) routes the call by
the message's constructor tag and injects the caller as the handler's first
argument, so the message must be a zero-argument sentinel and the call
handler must be declared first (tag 0). A message with a payload,
`Actor.call(pid, Add(5), 1000)`, type-checks but reaches whichever handler has
that tag, with the payload not delivered as written.

Wanted: a call handler that takes arguments, e.g. `on Add(reply_to, n : Int)`
called as `Actor.call(pid, Add(5), t)`, with the reply channel injected ahead
of the payload, in the interpreter and compiled runtime. Related typing work:
specs/todos/2026-11-04-actor-call-reply-untyped.md.

Design: `specs/2026-12-15-typed-actor-call-design.md` (typed reply channel; the payload is
part of it).

## Done

A call handler takes arguments: `on Add(reply_to : Reply(Int), n : Int)`, called as
`Actor.call(pid, Add(5), t)`. The constructor is the call handler's own message with a
leading slot for the channel, which the runtime fills; the call routes by the
constructor, so handler order no longer matters. Both backends. See
specs/progress/2026-12-18-typed-actor-call-backends.md and the fixtures
`test/native/typed_call_payload.march` and `typed_call_shared_name.march`.
