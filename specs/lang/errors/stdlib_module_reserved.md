---
layout: docs
title: "stdlib_module_reserved"
permalink: /docs/errors/stdlib_module_reserved/
---

# `stdlib_module_reserved`: your module cannot take this standard library module's place

A module of yours named like a standard library module normally takes its place
(`stdlib_module_replaced`). This error reports one that cannot, because other code in the
program was written for the standard library's:

- **`List`, `Map`, `Option`, `Result` and `String` are never replaced.** The prelude, the
  standard library's own impls and generated code call them.
- **Generated code calls the module.** `derive Json` calls `Json`, for example.
- **A standard library function your program uses calls the module**, and yours lacks a
  function it needs, or has it at another type.

A program whose own entry file is `mod List` is not affected: an entry file's functions are the
program's top level and replace no module.

## A program that triggers it

`list.march`, beside the program:

```march
mod List do
  fn second(xs) do
    match xs do
      Cons(_, Cons(y, _)) -> Some(y)
      _ -> None
    end
  end
end
```

and the program:

```text
mod Main do
  use List
  needs IO.Console

  fn main() do
    println(to_string(List.length([1, 2])))
  end
end
```

```text
`./list.march` declares `mod List`, but the standard library's `List` (`stdlib/list.march`)
cannot be replaced. [stdlib_module_reserved]
```

## The fix

Rename your module (and its file). The standard library's stays available beside it:

```march
mod Lists do
  fn second(xs) do
    match xs do
      Cons(_, Cons(y, _)) -> Some(y)
      _ -> None
    end
  end
end
```

## Why the rule exists

The calls that generated code and the standard library make are resolved by name. With another
module under that name, the program failed inside code you did not write ("`List(Int)` does not
implement interface `Eq`"), or called your function where the standard library's was meant.

See also: [the module system](../modules.md), `stdlib_module_replaced`.
