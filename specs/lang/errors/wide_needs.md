---
layout: docs
title: "wide_needs"
permalink: /docs/errors/wide_needs/
---

# `wide_needs`: a `needs` line asks for more than the module uses

A module declares a wide capability, such as `IO` or `IO.FileSystem`, and
everything its code does fits under narrower ones. The hint names them.

It is a hint, not a warning: the program is correct as it is. But a `needs`
line is what a reader, `forge audit` and a project's grants go by, and `IO`
tells them nothing.

## A program that triggers it

```march
mod Report do
  needs IO.FileSystem

  fn load(path : String) : String do
    match File.read(path) do
      Ok(Ok(text)) -> text
      _ -> ""
    end
  end
end
```

## The fix

Declare what the hint names. `forge fix` rewrites the line.

```march
mod Report do
  needs IO.FileRead

  fn load(path : String) : String do
    match File.read(path) do
      Ok(Ok(text)) -> text
      _ -> ""
    end
  end
end
```

When the module's other `needs` lines already cover everything it does, the
hint says to remove the wide one instead.

## When it stays silent

- The module holds `main`. Its `needs` is the authority the program asks for,
  so a wide one there is a choice.
- The module holds tests, or declares a `protocol`.
- A function's own `needs` clause names the wide capability.
- The module belongs to a dependency. The hint shows in that package's own
  build; `forge audit --narrow` is the place to hold a dependency to less.
- The entry has a scope, such as `IO.FileSystem("/etc")`.
- A body uses `restrict` or `mock`.
- It imports a module that imports it back, so what the import requires is not
  known yet.

See also: [`cap_needs`](cap_needs.md), a capability used and not declared, and
[the language reference](../capabilities.md). `forge audit --narrow` lists every
wide `needs` in a project, and the smallest grant for each dependency.
