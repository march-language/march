# A use checked before a generic function's definition was not compared with it

**Landed:** 2026-12-28.

Two programs that typechecked and should not:

```march
mod T do
  needs IO.Console
  fn b(r, k) do if k == 0 do r + 1 else a(r, k - 1) end end
  fn a(r, k) do if k == 0 do r else b(r, k - 1) end end
  fn main() needs IO.Console do Authority.must(println(to_string(a("s", 3)))) end
end
```

The interpreter stops with "builtin +: expected two numbers of the same type".
Compiled code adds 1 to the string's address and prints it.

```march
actor Box do
  state { n : Int }
  init { n: 0 }
  on Bump() do
    let p = h(state.n)
    { n: String.byte_size(p.item) }     -- `p.item` is an Int
  end
end
fn h(x) do { item: x } end
```

The actor crashes with "string_byte_length: expected string". With `h` written
above the actor, the mistake is a type error.

## Cause

Pass 1 bound every function to one placeholder variable. A use that came before the
definition unified with it. Two things were then wrong:

1. At the end of `check_fn` the placeholder was unified with the inferred type only
   when that type was not generic (or needed a field of a record). A generic
   definition was never compared with its early uses.
2. The placeholder sat at a level that the *user* generalized over. In the first
   program `a` got the type `r -> k -> r` for every `r` before `b` was known. In an
   actor's handler even `let p = h(..)` generalized over it.

The earlier plan, unifying the shared placeholder with one instance of every scheme,
would refuse correct programs: `id(1)` and `id("s")` in one handler, and a generic
wrapper above a `let` that calls a function below it.

## Fix

`lib/typecheck/typecheck_early.ml`; the records are in `typecheck_env.ml`.

- Each function has one `early_fn` per check. `instantiate` finds it from the scheme
  the name is bound to, so every way of using a name goes through it.
- A use of a function whose type is not final gets an instance of its own and is
  remembered (`use_early`): the annotation's scheme for a fully annotated function,
  else the arity and the annotated parts. What is unknown is a variable at
  `open_level`, below every body, so nothing generalizes over it.
- A function is checked two levels up. If its type still mentions a variable at
  `open_level` it stays `Open`: its users get a copy, to be compared later.
- `settle_early` closes open functions in dependency order, one strongly connected
  group at a time (Hindley-Milner's binding group), and compares each remembered use
  with the final scheme. This includes the scheme's constraints and the check that a
  generic parameter does not get a linear value.
- What would be decided at the end of a declaration waits while it depends on an
  early use: number and interface constraints, a field read from the result, and
  whether a binding is linear.

- A module's own function is bound from the start of the module, also over a builtin or
  interface method of its name (`show`, `hash`, `eq`, `compare`). The driver puts the
  standard library's declarations in the same unit as the program, and those mean the
  method: `with_stdlib_names` checks them with what the program's functions cover.
  Without it `println` took the type of a program's `show`
  (`test/native/iface_method_collision.march`).

Declarations are not reordered more than before.

- The REPL checks one stdlib module or input at a time with `Typecheck.check_decl`
  and keeps the environment. That entry point is a check of its own now, with its
  own table and the final `finish_early`. Without it a function that had waited for
  another one (`List.pmap`, `Set.contains`) stayed bound to its placeholder, and the
  REPL printed `#<tag:1>` for a list and `1` for `true`. The stdlib doctests
  (CI job `conformance`) found it; the `early_use` case "a module checked alone,
  used by later checks" pins it.

## Other places with the same hole

All were accepted, and are now refused at the wrong use:

| Early use | Note |
|---|---|
| a function above a module-level `let`, `actor`, `impl` or `mod`, of one below it | these end a run of functions |
| a module-level `let`, a lambda in one, an `impl` method, a `test` | |
| a group of private functions in a nested module | public ones were compared at the module's end |
| a nested module calling the entry module (`T.id(1)`) | |
| members with partial annotations, with `needs`, or one full annotation | |
| a `when` bound of an annotated function | the early scheme left it out |
| a function named like a builtin or prelude function | the early use got the builtin's type |
| a linear value given to a function that copies it, or a linear result dropped | |

## What is accepted now and was refused

- One generic function used at two types from an actor, across a `let`, or from a
  nested module that calls the entry module.
- A member of a recursive group used at two types inside the group, when its other
  parameters do not go through the group.

## What is refused and may look correct

A group member that is used at two types inside its group, in a parameter that also
goes through another member. That is polymorphic recursion, and one member of the
cycle needs a full annotation (every parameter and the result):

```march
fn ping(x, n) do if n == 0 do 0 else pong(x, n - 1) + pong("s", n - 1) end end
fn pong(x, n) do if n == 0 do 1 else ping(x, n - 1) end end     -- refused: `x` is a String
fn pong(x : a, n : Int) : Int do ... end                        -- accepted
```

Annotating `ping` instead works too, in either order. Uses of a fully annotated
member are compared last, with its type generalized as its signature says
(`close_group`); comparing them with its half-finished type tied `a` to one caller,
and the result depended on which member came first.

## Not covered

- A function that calls itself at another type is refused even with a full
  annotation, as before.
- A generic function that passes its argument on to one with a bound, and
  `fn dbl(x) do x + x end`, lose the constraint in any order:
  `specs/todos/2026-12-28-forwarded-when-bound-unchecked.md`.

## Tests

- `early_use` in `test/test_compiler.ml`.
- `test/errors/type_mismatch_67` to `_70`: the rendered errors.
- `test/native/early_use_generic.march`: correct early uses, compiled and interpreted.
