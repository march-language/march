---
layout: docs
title: "ambiguous_type"
permalink: /docs/errors/ambiguous_type/
---

# `ambiguous_type`: a bare type name that several modules declare

Two or more stdlib modules declare a variant type with the same short name
(`Logger.Level`, `Compress.Gzip.Level`, ...). Each is a type of its own, so a
bare `Level` that no enclosing module declares names none of them. The
message lists the candidates.

## A program that triggers it

```march
mod Main do
  needs IO.Console
  fn describe(l : Level) : String do
    match l do
      Logger.Info -> "info"
      _ -> "other"
    end
  end
  fn main() needs IO.Console do
    println(describe(Logger.Info))
  end
end
```

## The fix

Write the module-qualified name of the type you mean.

```march
mod Main do
  needs IO.Console
  fn describe(l : Logger.Level) : String do
    match l do
      Logger.Info -> "info"
      _ -> "other"
    end
  end
  fn main() needs IO.Console do
    println(describe(Logger.Info))
  end
end
```

## Why the rule exists

A type declared in a module is its own type: `Config.Error` and
`Compress.Error` have different constructors, and a value of one is never
accepted where the other is expected. A bare name that could mean either is
refused rather than resolved to one of them by accident.

See also: [the language reference](../modules.md).
