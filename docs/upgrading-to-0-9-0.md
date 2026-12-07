---
layout: docs
title: Upgrading to 0.9.0
nav_order: 2.13
permalink: /docs/upgrading-to-0-9-0/
---

# Upgrading from 0.8.x to 0.9.0

```sh
forge toolchain install v0.9.0
forge toolchain use v0.9.0
```

Projects that pin a toolchain can run `forge toolchain pin v0.9.0` from the
project root. The [changelog](https://github.com/march-language/march/blob/v0.9.0/CHANGELOG.md)
lists the full set of changes.

Start with `forge fix`. It applies the fixes the compiler can verify for most
of the changes below. Review the diff, then rerun `forge check` and
`forge test`.

## Write capture sets on public callbacks

In a public function's written signature, a function type without `needs` now
captures nothing. Passing a closure that does IO to such a parameter is
`capture_into_pure`. Returning one through such a result is
`capture_exceeds_signature`.

Write a capture variable on the parameter to accept any function, and list it
in the clause when the function calls it. A public function that runs a
parameter's variable without listing it is `capture_unlisted_call`.

```march
mod Each do
  fn each(xs : List(a), f : a -> b needs c) : List(b) needs c do
    List.map(xs, f)
  end
end
```

Write `needs ()` on a callback that must be pure. Unannotated parameters stay
inferred, and private functions are unaffected.

The rules apply to dependencies too. A dependency that has not migrated stops
compiling until its author runs `forge fix`, so update your dependencies to
releases built for 0.9.0 first.

A `type = "lib"` package also gets a new warning, `capture_bare_callback`, on
each public function whose bare callback parameter would reject its callers'
closures. Apps and dependency code do not get it.
[Writing capture sets in a public signature](capabilities.md#writing-capture-sets-in-a-public-signature)

## Move `main` to a `needs` clause

`fn main(c : Cap(IO.X))`, deprecated in 0.8, is now the error
`main_signature`. `forge fix` rewrites it to `fn main() needs IO.X`. The
`cap_narrow` and `root_cap` builtins are removed. Use `restrict` for a block
that needs less authority. [Capabilities](capabilities.md)

## Handle the actor registry's `Result`

`Actor.register`, `Actor.unregister`, `Actor.whereis` and `Actor.registered`
are now checked against `IO.Registry` at run time and return a `Result` whose
error is `CapError`. Wrap a call in `Authority.must(...)` where the program
already holds the authority.

```march
let pid = Authority.must(Actor.whereis("logger"))
```

A capability operation's `Result` that is dropped, as a statement or as
`main`'s result, now draws the warning `cap_result_discarded`. `forge fix`
wraps the call in `Authority.must(...)`. Write `let _ = ...` to discard a
refusal on purpose. Console output such as `println` is exempt.

## Give a `let` bound to a call one type

A block `let` that binds the result of a call, such as `let xs = mk()`, now
has a single type taken from its uses. Using it at two types is a
`type_mismatch`.

One case compiles and goes wrong at run time. `record_entries(r)` returns one
list, so every value read from it shares a type. If the values only reach
`to_string` or `==`, nothing is reported and a `Bool` field read next to a
`String` field is misread. Read each field with `record_get(r, "field")`
instead. Functions, literals, variables, lambdas and constructors are still
generalized.

## Check path scopes and TLS group lists

Run-time path scopes now follow symbolic links. A link inside
`IO.FileRead("/srv/")` that points outside it is refused, and a scope written
through a link admits what lies under the link's target. A scoped `needs` on
a nested or library module is now enforced for paths the module computes.

`Tls.set_groups` with only ML-KEM groups now requires TLS 1.3 and refuses a
handshake that did not agree on one of them. A list that includes a classical
group is still a preference only.
