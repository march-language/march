---
layout: docs
title: "entry_module_reference"
permalink: /docs/errors/entry_module_reference/
---

# `entry_module_reference`: a library module refers to the program's entry module

The entry module is the file a program is built from: the one with `main`. The
program loads every other module it uses.
Those modules may use each other, but none of them may refer to the entry module:
not its functions, constants, types, constructors, interfaces or actors, not the
modules nested in it, and not through `import` or `alias`.

## A program that triggers it

`app.march`, the entry:

```march
mod App do
  needs IO.Console
  fn bump(n : Int) : Int do n + 1 end
  fn main() needs IO.Console do
    println(int_to_string(Helper.twice(1)))
  end
end
```

and `helper.march`:

```march
mod Helper do
  fn twice(n : Int) : Int do App.bump(App.bump(n)) end
end
```

`march --check app.march`, running it and compiling it all report:

```text
`App.bump` refers to the program's entry module. A module that the program loads
cannot do that. [entry_module_reference]
```

## The fix

Move what both modules need into a module of its own, in its own file:

```march
mod Counting do
  fn bump(n : Int) : Int do n + 1 end
end
```

Now `App` and `Helper` both call `Counting.bump`. For a function there is a second
way: take it as an argument, and let the entry pass it.

```march
mod Helper do
  fn twice(f : Int -> Int, n : Int) : Int do f(f(n)) end
end
```

`App` then calls `Helper.twice(bump, 1)`.

## Why the rule exists

The entry module is the start of one program. A library that refers to it only
works in that program, and not in a test or in another program that loads the same
library.

The rule is about the build, not about the file. When another program or a test
imports `App`, `App` is a library there, and the modules beside it may refer to it.
A test file (`test_*.march`, `*_test.march`) is not an entry for this rule: the test
files of a project may call each other.

See also: [the language reference](../modules.md).
