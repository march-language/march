---
layout: docs
title: "capture_exceeds_param"
permalink: /docs/errors/capture_exceeds_param/
---

# `capture_exceeds_param`: a value does more than the place it is put allows

A public function's parameter, or a declared type's field, can write a set of
scopes for the function values it takes: `f : Int -> Int needs IO.Console`, or
`type Sink = Sink(String -> Result((), CapError) needs IO.Console)`. Every
function passed there may do only that. This error means the value passed (or
put in the field) reaches something the written set does not cover.

## A program that triggers it

```march
mod Main do
  needs IO

  fn apply(f : Int -> Int needs IO.Console, x : Int) : Int do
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

`apply` promises its callers that `f` only prints, and the lambda reads a file.

## The fix

Pass a function that stays inside the set, or widen the set in the signature
(`needs (IO.Console, IO.FileRead)`). If the function should accept any
function value, give the parameter a capture variable instead of scopes:
`f : Int -> Int needs c`, and say `needs c` on the function if it calls `f`.
