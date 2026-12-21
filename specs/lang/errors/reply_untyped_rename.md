---
layout: docs
title: "reply_untyped_rename"
permalink: /docs/errors/reply_untyped_rename/
---

# `reply_untyped_rename`: an untyped call handler replies with `Actor.reply`

A call handler declares its reply channel as its first parameter. Annotated,
`reply_to : Reply(T)`, the handler is a typed call handler: `Actor.call` returns its
answer as a `T`, and `Actor.reply` checks that the value is one. Left unannotated, the
handler is the untyped call form that `Actor.call_untyped` reaches, and it answers
with `Actor.reply_untyped`.

`Actor.reply` takes a typed `Reply(T)`, so using it on an unannotated channel makes the
channel typed, and linear, without saying which type. This diagnostic reports that once,
at the parameter. Where the handler then breaks a linearity rule (it answers on only
some paths, or keeps the channel in a closure), the diagnostic is an error and replaces
the linearity error. Where the handler still checks, it is a hint.

Its fix renames each `Actor.reply` on that parameter to `Actor.reply_untyped`, and
`forge fix` applies it, so code written before calls were typed migrates in one run
with no hand edits. The untyped form is deprecated, so the same run then moves the
handler on to the typed form where it can (see `reply_param_unannotated`).

## A program that triggers it

```march
mod Main do
  needs IO.Console

  type CountReq = CountReq

  actor Counter do
    state { count : Int, ready : Bool }
    init  { count: 0, ready: true }

    on Tally(reply_to) do
      if state.ready do
        Actor.reply(reply_to, state.count)
      else
        ()
      end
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

Either keep the untyped form and reply with `Actor.reply_untyped` (what `forge fix`
does), or make the handler a typed call handler: annotate the channel, answer on every
path, and call it with the handler's own constructor.

```march
mod Main do
  needs IO.Console

  actor Counter do
    state { count : Int, ready : Bool }
    init  { count: 0, ready: true }

    on Tally(reply_to : Reply(Int)) do
      if state.ready do
        Actor.reply(reply_to, state.count)
      else
        Actor.abandon(reply_to, "not ready")
      end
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

The typed form is the one to write in new code: the caller's result type is checked, and
the compiler reports a handler that can return without answering.
