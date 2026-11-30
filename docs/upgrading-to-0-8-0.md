---
layout: docs
title: Upgrading to 0.8.0
nav_order: 2.14
permalink: /docs/upgrading-to-0-8-0/
---

# Upgrading from 0.7.x to 0.8.0

```sh
forge toolchain install v0.8.0
forge toolchain use v0.8.0
```

Projects that pin a toolchain can run `forge toolchain pin v0.8.0` from the
project root. The [changelog](https://github.com/march-language/march/blob/v0.8.0/CHANGELOG.md)
lists the full set of changes.

## Request authority with `needs`

Move `main`'s launch grant to a `needs` clause. The old
`fn main(c : Cap(IO.X))` form emits `deprecated_main_cap` in 0.8.0 and is
scheduled for removal in the next release. Remove `Cap(IO.*)` parameters from
other functions and their call sites. `forge fix` can apply the changes it can
verify. Review the diff and rerun `forge check` and `forge test`.

Rewrite `cap_narrow` and `root_cap` code using `restrict` for blocks that need
less authority. Use `mock` blocks for IO tests previously written with
`with_cap`. Calls to generated choreography runners and `SessionNode.run*`
also drop their IO capability arguments. Role `needs` clauses still bound what
the compiler can trace from the role body. [Capabilities](capabilities.md)

## Handle capability refusals

Checked operations return an outer `Result` whose error is `CapError`.
An operation that already returned `Result` retains it inside the outer one.
For example, handle a refused read separately from a filesystem error. Use
`Authority.must` where a refusal should stop the program.

```march
mod ReadInput do
  needs IO.Console
  needs IO.FileRead

  fn main() : Unit needs IO.Console, IO.FileRead do
    match File.read("input.txt") do
    Ok(Ok(contents)) -> Authority.must(IO.puts(contents))
    Ok(Err(_)) -> Authority.must(IO.warn("Could not read input.txt"))
    Err(error) -> Authority.must(IO.warn(Authority.describe(error)))
    end
  end
end
```

`--grant` and `MARCH_GRANT` narrow the launch request. A scoped `needs`
declaration on a non-entry module is checked at compile time. Filesystem scopes
match paths lexically, and remote children run with the receiving node's launch
authority. [Runtime authority](capabilities.md#run-time-authority)

## Give named Vaults a concrete element type

A named table keeps its element type until closed. An open, lookup, or
namespace access that requests a conflicting type returns `ByVaultType` in its
`CapError`. Add a type annotation when the compiler cannot infer the element
type, especially when the REPL opens a table in one submission and writes to it
in the next.

```march
let counters : Vault(Int) = Authority.must(Vault.open("counters"))
```

When a generic callback opens a named table, pass a lambda that opens it with a
concrete element type. [Vault cookbook](cookbook/vault.md)

## Check serialized data and import resolution

JSON serialization now escapes all control bytes in string values and object
keys. Update fixtures that expected raw control bytes. MessagePack decoding
rejects signed or unsigned integers outside March's `Int` range. Handle the
decoder error when a producer can send wider integers.

Compiled entry modules now resolve unqualified imported names the same way as
the interpreter. Check sites that shared a name with the prelude and qualify the
call where you intend to select a specific function.
