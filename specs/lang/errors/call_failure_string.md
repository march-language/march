---
layout: docs
title: "call_failure_string"
permalink: /docs/errors/call_failure_string/
---

# `call_failure_string`: `Actor.call`'s error used as a `String`

`Actor.call` returns `Result(T, Actor.CallFailure)`. Before, its error was a `String`,
and code told the reasons apart by matching the text. The error is now a variant:

```
type CallFailure = CallTimeout | Abandoned(String) | ActorDied | NotAlive | ActorNotFound
```

| Before | After |
|---|---|
| `"no reply (timeout or unhandled Call)"`, `"timeout"` | `Actor.CallTimeout` |
| `"abandoned"` (the runtime gave up on the call) | `Actor.Abandoned("")` |
| `"abandoned: <reason>"` (`Actor.abandon(reply_to, reason)`) | `Actor.Abandoned("<reason>")` |
| `"actor died"` | `Actor.ActorDied` |
| `"actor not alive"` | `Actor.NotAlive` |
| `"actor not found"` | `Actor.ActorNotFound` |

This diagnostic reports code written for the old type, with a fix `forge fix` applies:

- **A string pattern** in an `Err` arm (`Err("actor died")`): the fix writes the
  constructor (`Err(Actor.ActorDied)`).
- **A guard comparing the error** (`Err(e) when e == "actor died"`), where the arm's body
  does not use `e`: the fix writes the constructor pattern and drops the guard.
- **A comparison** (`e == "actor died"`): the fix compares with the constructor
  (`CallFailure` derives `Eq`).
- **The error used as text** (`"failed: " ++ e`): the fix writes
  `Actor.CallFailure.to_string(e)`, which gives the old text exactly, so output does not
  change. `println(e)` and `"${e}"` need nothing: `CallFailure` has a `Show`.

A string no constructor stands for (one the runtime never produced, or a prefix test
such as `String.starts_with(e, "abandoned")`) gets no fix: match a constructor by hand
(`Err(Actor.Abandoned(reason))`). The constructors are written qualified because
`CallTimeout` and `ActorNotFound` are also constructors of other stdlib types.

Run `forge fix` in the project to apply every fix at once.

## A program that triggers it

```march
mod Main do
  needs IO.Console

  actor Worker do
    state { busy : Bool }
    init  { busy: true }

    on Ask(reply_to : Reply(Int)) do
      Actor.abandon(reply_to, "busy")
      state
    end
  end

  fn main() needs IO.Console do
    let pid = spawn(Worker)
    match Actor.call(pid, Ask, 1000) do
      Ok(n) -> println(int_to_string(n))
      Err("actor died") -> println("the worker died")
      Err(e) -> println("no answer: " ++ e)
    end
  end
end
```

## The fix

```march
mod Main do
  needs IO.Console

  actor Worker do
    state { busy : Bool }
    init  { busy: true }

    on Ask(reply_to : Reply(Int)) do
      Actor.abandon(reply_to, "busy")
      state
    end
  end

  fn main() needs IO.Console do
    let pid = spawn(Worker)
    match Actor.call(pid, Ask, 1000) do
      Ok(n) -> println(int_to_string(n))
      Err(Actor.ActorDied) -> println("the worker died")
      Err(e) -> println("no answer: " ++ Actor.CallFailure.to_string(e))
    end
  end
end
```

## Why the rule exists

A string can be misspelled, and nothing checks that a match on strings covers every
reason. A variant lets the compiler check both: a match on `Actor.CallFailure` names
only reasons that exist, and the exhaustiveness check reports one left out.
