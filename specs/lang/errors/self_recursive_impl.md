---
layout: docs
title: "self_recursive_impl"
permalink: /docs/errors/self_recursive_impl/
---

# `self_recursive_impl`: an `Eq` or `Ord` impl that only calls itself

An `impl Eq(T)` whose `eq` body is just `a == b`, `a != b`, `eq(a, b)` or
`Eq.eq(a, b)` on its own two parameters, or an `impl Ord(T)` whose `compare`
is just `compare(a, b)` or `Ord.compare(a, b)`, never returns. `==` on two
values of `T` runs `T`'s `eq`, which runs `==` on the same two values again,
forever, on every backend. A warning does not change the exit status, but the
first `==` on the type hangs the program.

## A program that triggers it

```march
mod Main do
  needs IO.Console

  type Meters = Meters(Int)

  impl Eq(Meters) do
    fn eq(a, b) do a == b end
  end

  fn main() do
    println(to_string(Meters(1) == Meters(1)))
  end
end
```

## The fix

Compare the fields, or let `derive` write the impl:

```march
mod Main do
  needs IO.Console

  type Meters = Meters(Int)
  derive Eq for Meters

  fn main() do
    println(to_string(Meters(1) == Meters(1)))
  end
end
```

Write the impl by hand only when equality is not field-by-field, for example
two fractions that are equal after reducing:

```march
type Frac = Frac(Int, Int)

impl Eq(Frac) do
  fn eq(a, b) do
    match (a, b) do (Frac(n1, d1), Frac(n2, d2)) -> n1 * d2 == n2 * d1 end
  end
end
```

## Why the rule exists

Older code used `fn eq(x, y) do eq(x, y) end` as a placeholder that only
declared the type `Eq`. Compiled code then ignored the impl and compared the
values field by field, so the placeholder seemed to work. `==` now calls the
type's own impl on every backend, as the interpreter always did, so the
placeholder loops. On a primitive type (`impl Eq(Int)`), `==` is the builtin
comparison and the body is fine; this warning does not fire there.
