---
layout: docs
title: "reply_misplaced"
permalink: /docs/errors/reply_misplaced/
---

# `reply_misplaced`: a reply channel somewhere it cannot be followed

A call's reply channel (`Reply(T)`) is linear: it is answered exactly once. The runtime
also follows it, so that a call whose holder dies, or which is dropped unanswered,
fails at once instead of waiting out its timeout. It can follow a channel in these
places, and only these:

- a handler's parameter;
- a local variable;
- an actor's state field: the channel alone, `Option(Reply(T))`, or the value type of a
  `LinearMap`;
- an argument of an actor message that is not itself a call, which hands the channel
  to another actor.

Anywhere else is rejected: inside a tuple, a list, a record or a variant of your own, a
call's payload, a reply's value (`Reply(Reply(T))`), or a state field of another type.

## A program that triggers it

```march
mod Main do
  needs IO.Console

  actor Queue do
    state { waiters : List(Reply(Int)) }
    init  { waiters: Nil }

    on Wait(reply_to : Reply(Int)) do
      { waiters: Cons(reply_to, state.waiters) }
    end
  end

  fn main() needs IO.Console do
    let pid = spawn(Queue)
    println("started")
  end
end
```

## The fix

Keep waiting callers in a `LinearMap`, keyed by whatever later decides who is answered:

```march
mod Main do
  needs IO.Console

  actor Queue do
    state { waiters : LinearMap(Int, Reply(Int)), next : Int }
    init  { waiters: LinearMap.empty_int(), next: 0 }

    on Wait(reply_to : Reply(Int)) do
      match LinearMap.put(state.waiters, state.next, reply_to) do
        (displaced, waiters) ->
          release(displaced)
          { waiters: waiters, next: state.next + 1 }
      end
    end
  end

  fn release(r : Option(Reply(Int))) : Unit do
    match r do
      Some(old) -> Actor.abandon(old, "replaced")
      None -> ()
    end
  end

  fn main() needs IO.Console do
    let pid = spawn(Queue)
    println("started")
  end
end
```
