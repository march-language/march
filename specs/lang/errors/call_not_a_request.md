---
layout: docs
title: "call_not_a_request"
permalink: /docs/errors/call_not_a_request/
---

# `call_not_a_request`: `Actor.call` given something other than a call handler's constructor

`Actor.call(pid, Msg(args), timeout_ms)` takes the constructor of a call handler, one
whose first parameter is `reply_to : Reply(T)`, and returns the handler's answer as a
`Result(T, Actor.CallFailure)`. This diagnostic reports two other things passed to it:

- **A plain value, the untyped call form.** Before calls were typed, `Actor.call` took a
  zero-argument sentinel value and routed it by its tag. That form is now
  `Actor.call_untyped`, and the fix renames the call (`forge fix` applies it). The
  untyped form is deprecated, so the same `forge fix` run then moves the call on to
  the typed form where it can (see `reply_param_unannotated`).
- **A message whose handler takes no reply channel.** Nothing would answer the call.
  Send it with `Actor.cast` (or `send`), or give the handler a `Reply(T)` first
  parameter.

## A program that triggers it

```march
mod Main do
  needs IO.Console

  type CountReq = CountReq

  actor Counter do
    state { count : Int }
    init  { count: 0 }

    on Tally(reply_to) do
      Actor.reply_untyped(reply_to, state.count)
      state
    end
  end

  fn main() needs IO.Console do
    let pid = spawn(Counter)
    match Actor.call(pid, CountReq, 1000) do
      Ok(n)  -> println(int_to_string(n))
      Err(e) -> println(e)
    end
  end
end
```

## The fix

Keep the untyped form under its new name (what `forge fix` does first; the untyped
form is deprecated, and the next fixes move it on):

```march
mod Main do
  needs IO.Console

  type CountReq = CountReq

  actor Counter do
    state { count : Int }
    init  { count: 0 }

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

Or make it a typed call, the form to write: annotate `reply_to : Reply(Int)`, reply with
`Actor.reply`, and call `Actor.call(pid, Tally, 1000)`. The sentinel type is then no
longer needed.
