---
layout: docs
title: "stdlib_module_replaced"
permalink: /docs/errors/stdlib_module_replaced/
---

# `stdlib_module_replaced`: your module takes a standard library module's place

A file of yours declares a module with the name of a standard library module, and the program
loads it. Your module is then the only one of that name in the program. This is a warning,
because it may be what you want; it names both files.

Your module is loaded when:
- `use`, `import` or `alias` names it and a search directory (the entry file's own, or one on
  `MARCH_LIB_PATH`) holds the file the name maps to: `config.march` for `Config`, declaring
  `mod Config`;
- or it is in a directory on `MARCH_LIB_PATH` (a forge project's `lib/`) and the program
  refers to it.

For a standard library name that is not one of the long-standing ones (`Parser`, `Node`, ...), an
import also finds your module in a file of another name under a search directory.

## A program that triggers it

`config.march`, beside the program:

```march
mod Config do
  fn port() : Int do 8080 end
end
```

and the program:

```text
mod Main do
  use Config
  needs IO.Console

  fn main() do
    println(to_string(Config.port()))
  end
end
```

`march` warns, and prints `8080`:

```text
`./config.march` declares `mod Config`, so `Config` is this module in the whole program and not
the standard library's (`stdlib/config.march`). [stdlib_module_replaced]
```

## The fix

Nothing, if you mean to replace it. To use both, rename yours:

```march
mod AppConfig do
  fn port() : Int do 8080 end
end
```

## Why the rule exists

Before this rule, `use Config` silently bound to the standard library's module when the file sat
beside the program, and to yours when it sat on `MARCH_LIB_PATH`. Now yours is used in both
places, and the compiler says so, since a stray file of that name changes what a program calls.

See also: [the module system](../modules.md), `stdlib_module_reserved`.
