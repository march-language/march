---
layout: docs
title: "capture_set_misplaced"
permalink: /docs/errors/capture_set_misplaced/
---

# `capture_set_misplaced`: a capture set written where nothing reads it

A capture set (`needs c`, `needs IO.Console`) written inside a type says what a
function value may capture. Only two places read it: a public function's
signature, which callers rely on, and a declared type's field. Everywhere else
the compiler infers the set from the code, so a written one would be ignored.
Rather than ignore it, the compiler reports it.

## A program that triggers it

```march
mod Main do
  pfn twice(f : Int -> Int needs c, x : Int) : Int do
    f(f(x))
  end

  fn main() do
    let _ = twice(fn n -> n + 1, 1)
    ()
  end
end
```

## The fix

Remove the `needs` from the private function, the `let` annotation or the
lambda parameter: `pfn twice(f : Int -> Int, x : Int) : Int`. Make the function
public (`fn`) if its signature should say what `f` may capture.
