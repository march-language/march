---
layout: docs
title: "reply_param_unannotated"
permalink: /docs/errors/reply_param_unannotated/
---

# `reply_param_unannotated`: a call handler's channel has no type

A call handler declares its reply channel as its first parameter. Annotated,
`reply_to : Reply(T)`, the handler is a typed call handler: `Actor.call` returns its
answer as a `T`, and `Actor.reply` checks that the value is one. Left unannotated and
answered with `Actor.reply_untyped`, it is the untyped call form, which is deprecated:
nothing checks that the caller expects the type the handler answers.

This warning is reported once, at the parameter. Its fix annotates the parameter with
the type of the values the handler answers, renames the handler's `Actor.reply_untyped`
calls to `Actor.reply`, and rewrites the calls of the handler in the same file to the
typed form, `Actor.call(pid, Handler, timeout_ms)`. `forge fix` applies it. A call in
another file gets the same rewrite on its own `deprecated` warning once the handler is
typed, and a caller that used the call's error as text then gets
`call_failure_string`, so one `forge fix` run moves the
whole project.

`forge fix` leaves the handler alone, and the warning says why, when the type cannot be
inferred (the handler answers with values of different types, or of a type not known
where it answers) or when a typed channel would not check: a `Reply(T)` is linear, so the
handler must answer exactly once on every path, and a channel kept with
`actor_reply_retain` must be annotated by hand. It also leaves alone a fix that would
break the program elsewhere: a helper that takes the results of a typed call and of an
untyped one alike would be handed two error types.

## A program that triggers it

```march
mod Main do
  needs IO.Console

  type CountReq = CountReq

  actor Counter do
    state { count : Int }
    init  { count: 3 }

    on Tally(reply_to) do
      Actor.reply_untyped(reply_to, state.count)
      state
    end
  end

  fn main() needs IO.Console do
    let pid = spawn(Counter)
    match Actor.call_untyped(pid, CountReq, 1000) do
      Ok(n)  -> println(int_to_string(n))
      Err(e) -> println(e)
    end
  end
end
```

## The fix

Annotate the channel, answer with `Actor.reply`, and call the handler with its own
constructor. The sentinel type is then unused; no warning reports an unused type, so
delete it by hand.

```march
mod Main do
  needs IO.Console

  actor Counter do
    state { count : Int }
    init  { count: 3 }

    on Tally(reply_to : Reply(Int)) do
      Actor.reply(reply_to, state.count)
      state
    end
  end

  fn main() needs IO.Console do
    let pid = spawn(Counter)
    match Actor.call(pid, Tally, 1000) do
      Ok(n)  -> println(int_to_string(n))
      Err(e) -> println(e)
    end
  end
end
```

See also: [the language reference](../actors.md#older-code-actorcall_untyped).
