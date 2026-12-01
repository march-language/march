---
layout: docs
title: "capture_unlisted_call"
permalink: /docs/errors/capture_unlisted_call/
---

# `capture_unlisted_call`: a public function runs a capture variable its clause does not list

A capture variable on a parameter (`f : a -> b needs c`) stands for whatever the
caller's function value may do. A public function that runs that value, by
calling it or by passing it to something that calls it, must say so in its
`needs` clause: `fn each(f : a -> b needs c) : () needs c`. Otherwise the
signature hides that calling `each` may run the caller's function.

Concrete scopes in a parameter's set are not charged to the clause: a function
value runs under its own authority. Only variables (and the parameter names a
set may use) are.

## A program that triggers it

```march
mod Main do
  needs IO

  fn twice(f : Int -> Int needs c, x : Int) : Int do
    f(f(x))
  end

  fn main() do
    println(int_to_string(twice(fn n -> n + 1, 1)))
  end
end
```

`twice` calls `f`, but its clause does not list `c`.

## The fix

Add the variable to the clause:

```march
fn twice(f : Int -> Int needs c, x : Int) : Int needs c do
  f(f(x))
end
```

`forge fix` makes this edit. A clause of capture variables alone sets no
run-time limit; to limit the function's own reach as well, write its scopes
next to the variables (`needs IO.Console, c`, or `needs (), c` for none).
