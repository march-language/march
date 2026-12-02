---
layout: docs
title: "capture_into_pure"
permalink: /docs/errors/capture_into_pure/
---

# `capture_into_pure`: a capturing value passed where the signature says "captures nothing"

In a public function's signature, a function type or a type that holds
function values, written without `needs`, captures nothing:
`fn apply(f : Int -> Int, x : Int)` promises that `f` reaches no authority.
This error means a call passes a value that does: a lambda that reads a file,
say, or a record whose closures print.

A type variable (`x : a`) is not bare in this sense: it stands for whatever
the caller's type holds. An unannotated parameter (`fn apply(f, x)`) is
inferred, and a private function (`pfn`) is inferred throughout.

## A program that triggers it

```march
mod Main do
  needs IO

  fn apply(f : Int -> Int, x : Int) : Int do
    f(x)
  end

  fn main() do
    let n = apply(fn x ->
      match Authority.must(File.read("count.txt")) do
        Ok(_) -> x + 1
        Err(_) -> x
      end, 1)
    ()
  end
end
```

`apply`'s signature says `f` captures nothing, and the lambda reads a file.

## The fix

If `apply` should accept functions that capture, give the parameter a capture
variable and, because `apply` runs `f`, list the variable in its clause:

```march
fn apply(f : Int -> Int needs c, x : Int) : Int needs c do
  f(x)
end
```

`forge fix` makes this edit when the function is in the same file as the call.
A capture variable in the clause sets no run-time limit: it says that calling
`apply` may run what `f` carries. If `apply` really should take only pure
functions, pass one.
