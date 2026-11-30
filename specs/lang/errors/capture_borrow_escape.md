---
layout: docs
title: "capture_borrow_escape"
permalink: /docs/errors/capture_borrow_escape/
---

# `capture_borrow_escape`: a public function keeps a handle it was only lent

A handle parameter of a public function (`h : File.Handle`, `s : Socket`) is
*borrowed*: the function may read and write through it, but not keep it. A
caller can then pass it a scoped handle, one that `File.with_open` closes when
its callback returns. This warning means the function keeps the handle: it
returns a value that holds it, stores it in a table, sends it to an actor, or
hands it to code the compiler cannot follow.

It is a warning in this release and becomes an error with the rest of the
public-signature rule.

## A program that triggers it

```march
mod Main do
  needs IO

  type Reader = Reader(File.Handle)

  fn reader(h : File.Handle) : Reader do
    Reader(h)
  end

  fn main() do () end
end
```

## The fix

A function that hands the handle back inside its result says so on the result
type, by naming the parameter:

```text
fn reader(h : File.Handle) : (Reader needs h) do
  Reader(h)
end
```

A caller inside a `with_open` callback then gets a `Reader` that cannot leave
the callback either, and a caller with an ordinary handle gets an ordinary
`Reader`. A function that stores the handle somewhere else (a table, an actor)
cannot say that in its signature: take an ordinary handle the caller opened
with `File.open`, and document that the function keeps it.
