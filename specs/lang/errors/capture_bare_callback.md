---
layout: docs
title: "capture_bare_callback"
permalink: /docs/errors/capture_bare_callback/
---

# `capture_bare_callback`: a library's public function takes a callback that captures nothing

A warning, reported only for a library package: `forge build`, `forge check`
and `forge fix` pass `--library` to the compiler for a `type = "lib"` package
(`march check --library FILES`, `march --check --library FILE`).

In a public function's signature, a function type written without `needs`, or
a type that holds function values, captures nothing (see
[`capture_into_pure`](capture_into_pure.md)). So a caller cannot pass it a
lambda that logs, reads a file or calls a service: their call is rejected
with `capture_into_pure`, in their code, and the fix is a change to your
signature, which they cannot make. The library's own build is clean, because
nothing in the library passes such a callback. This warning moves the finding
to the library's author.

## A program that triggers it

```march
mod Jobs do
  fn register(name : String, performer : String -> Result((), String)) : String do
    match performer(name) do
      Ok(_) -> name
      Err(e) -> e
    end
  end
end
```

Checked as a library (`march --check --library jobs.march`), `register` is
reported: a performer almost always does IO, and every such caller would be
rejected.

A parameter whose type holds functions is reported the same way: a record or
variant with a function field, or `List(Conn -> Conn)`.

## The fix

Give the parameter a capture variable and, because `register` runs it, list
the variable in its clause:

```march
fn register(name : String, performer : String -> Result((), String) needs c) : String needs c do
```

`forge fix` makes this edit. When the function also returns what the
parameter carries (it wraps the callback in a value it returns, say), the
result needs the variable too; the fix does not write that part, so it is
offered but not applied unasked. Add it to the result yourself:
`(Cmd(b) needs c)`.

If the callback should take only pure functions, say so with `needs ()`:

```march
fn custom(f : Int -> Int needs (), attempt : Int) : Int do
  f(attempt)
end
```

`needs ()` means the same as the bare type, without the warning.

Not reported: a private function (`pfn`), a parameter whose type is a type
variable (`f : a`), a test module, and a dependency's functions (only the
package's own files, the ones listed on the command line, are checked).
