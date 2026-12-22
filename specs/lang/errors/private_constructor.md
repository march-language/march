---
layout: docs
title: "private_constructor"
permalink: /docs/errors/private_constructor/
---

# `private_constructor`: a constructor that only its own module can use

The constructors of a `ptype` and of an `opaque type` belong to the module that declares the type.
Another module can hold a value of the type and pass it to that module's functions, but it cannot
build one with the constructor or take one apart in a `match`. That holds for your modules and for
the standard library's.

The message names the module's public functions that make the type, or read it, when there are any.

## A program that triggers it

```march
mod Main do
  needs IO.Console

  fn main() do
    println(Decimal.to_string(Decimal.Decimal(3, 2)))
  end
end
```

```text
`Decimal` is a private constructor of `Decimal.Decimal`: only module `Decimal` can build a value
with it. [private_constructor]
Build one with `Decimal.from_int`, `Decimal.from_int_scaled` or `Decimal.from_string`.
```

## The fix

Call the function the message names:

```march
mod Main do
  needs IO.Console

  fn main() do
    println(Decimal.to_string(Decimal.from_int_scaled(3, 2)))
  end
end
```

In your own module, declare the type with `type` if other modules are meant to match on it.

## Why the rule exists

A module that keeps its constructors private can promise things about every value of the type: a
`BigInt` has no leading zero digits, a `Map`'s tree is balanced on its hash. A value built outside
the module skips the functions that keep the promise, and code that opens one depends on a
representation the module may change.

See also: [visibility](../modules.md#visibility).
