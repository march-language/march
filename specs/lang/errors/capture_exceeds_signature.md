---
layout: docs
title: "capture_exceeds_signature"
permalink: /docs/errors/capture_exceeds_signature/
---

# `capture_exceeds_signature`: a public function returns more than its signature says

A public function can say what the value it returns may capture, by writing a
capture set on its result type: `fn new() : (Client needs IO.NetConnect("api.weather.com/v1/"))`.
Callers read that signature to know what the value can do. This error means
the body returns a value that can do more than the signature says: it reaches
a scope the set does not cover, or it runs what one of the function's
parameters carries and the set does not name that parameter's variable.

## A program that triggers it

```march
mod Weather do
  needs IO

  type Client = Client(String -> Result(String, String))

  fn report(city : String) : Result(String, String) do
    match Authority.must(File.read("/var/cache/" ++ city)) do
      Ok(s) -> Ok(s)
      Err(_) -> Err("no report")
    end
  end

  fn new() : (Client needs IO.Console) do
    Client(fn city -> report(city))
  end

  fn main() do () end
end
```

`new` says its `Client` captures `IO.Console`, but the function inside it reads
files, so the `Client` reaches `IO.FileRead`.

## The fix

Write what the value really reaches, or make the body do less:

```text
fn new() : (Client needs IO.FileRead("/var/cache/")) do
  Client(fn city -> report(city))
end
```

When the value runs a function the caller passed in, name that parameter's
capture variable in the result:

```text
fn compose(f : b -> d needs p, g : a -> b needs q) : (a -> d needs (p, q)) do
  fn x -> f(g(x))
end
```

A set written on an arrow is also the set of every position inside it, so
when the returned function takes or returns a value that holds functions, say
that those positions capture nothing; `forge fix` writes it this way:

```text
fn serve(root : String) : ((Conn needs ()) -> (Conn needs ()) needs IO.FileRead) do
  fn conn -> handle(root, conn)
end
```

Written as `(Conn -> Conn needs IO.FileRead)`, the `Conn` it returns would
capture `IO.FileRead` too, and a caller could not pass it to a function that
takes a bare `Conn`. When the returned value really does reach the set, leave
that position bare: `((Conn needs ()) -> Conn needs IO)`.

A signature may say more than the body needs; it may not say less. The set on
the result type goes in parentheses, because a bare `needs` after the result
type is the function's own clause.
