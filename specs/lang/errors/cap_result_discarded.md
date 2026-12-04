---
layout: docs
title: "cap_result_discarded"
permalink: /docs/errors/cap_result_discarded/
---

# `cap_result_discarded`: a capability operation's refusal is thrown away

Every capability operation returns `Result(T, CapError)`: `Err` when the
authority the code runs under refuses it. This warning reports a place where
that `Result` is thrown away unread: a call written as a statement (any line
of a block but its last), or the result `main` returns. A refusal there is
silent; the program carries on as if the server were listening, the file
written or the name registered.

Console output is exempt. A `println` on its own line, a helper whose result
is a `println`'s, and a `main` that ends in one need nothing: a refused print
has nowhere to report its refusal. The warning is about the other operations,
such as `HttpServer.listen`, `HttpServer.bind_host`, `File.write`, and the
actor registry (`Actor.register`, `Actor.unregister`, `Actor.whereis`,
`Actor.registered`).

The fix, which `forge fix` applies, wraps the call in `Authority.must(...)`,
which takes the value and panics with the refusal's description. That is what
the release notes tell programs written before these operations could be
refused to do, and it keeps the old behaviour of a program that ran with the
authority it needed.

## A program that triggers it

```march
mod Main do
  needs IO.Console, IO.FileWrite

  fn main() do
    File.write("/tmp/march-report.txt", "done\n")
    println("saved")
  end
end
```

## The fix

Take the value and panic on a refusal:

```march
mod Main do
  needs IO.Console, IO.FileWrite

  fn main() do
    Authority.must(File.write("/tmp/march-report.txt", "done\n"))
    println("saved")
  end
end
```

Or handle the refusal (`match`, `let?`), or discard the result on purpose with
`let _ = File.write(...)`, which the warning leaves alone.

## Why the rule exists

Authority is given, not declared: code runs with what its caller allows, and
an operation outside that is refused as a value, never a crash. A value only
helps if someone reads it. A statement drops it, so a server started under a
launch that does not grant its port, or a registry call inside a `restrict`
block, would fail without a word.

See also: [`cap_result_unhandled`](cap_result_unhandled.md), the same result
used where its value is wanted, and [the language reference](../capabilities.md).
