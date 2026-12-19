---
layout: docs
title: "call_sent_as_cast"
permalink: /docs/errors/call_sent_as_cast/
---

# `call_sent_as_cast`: a call handler's message sent without `Actor.call`

A handler whose first parameter is `reply_to : Reply(T)` is a call handler: the runtime
gives it the caller's reply channel, and it must answer. Its constructor therefore
builds a call request, `Request(Actor, T)`, that only `Actor.call` sends, because only
`Actor.call` has a caller waiting for the answer. `send`, `Actor.cast`, `send_checked`
and a timer (`Actor.send_after`) deliver a message nobody waits on, so they refuse one.

## A program that triggers it

```march
mod Main do
  needs IO.Console

  actor Counter do
    state { count : Int }
    init  { count: 0 }

    on Bump(reply_to : Reply(Int), n : Int) do
      let c = state.count + n
      Actor.reply(reply_to, c)
      { count: c }
    end
  end

  fn main() needs IO.Console do
    let pid = spawn(Counter)
    send(pid, Bump(5))
    println("sent")
  end
end
```

## The fix

Call it, and use the answer:

```march
mod Main do
  needs IO.Console

  actor Counter do
    state { count : Int }
    init  { count: 0 }

    on Bump(reply_to : Reply(Int), n : Int) do
      let c = state.count + n
      Actor.reply(reply_to, c)
      { count: c }
    end
  end

  fn main() needs IO.Console do
    let pid = spawn(Counter)
    match Actor.call(pid, Bump(5), 1000) do
      Ok(n)  -> println(int_to_string(n))
      Err(e) -> println(e)
    end
  end
end
```

If no caller needs an answer, give the actor a handler without a reply channel
(`on Add(n : Int)`) and send that instead.
