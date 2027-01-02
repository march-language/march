# A comparison on a generic parameter is checked at the call

```march
fn lt(x : t, y : t) : Bool do x < y end
type Hue = Red | Green
lt(Red, Green)
```

passed `--check`. The interpreter then stopped with "builtin <: no `Ord` implementation for this
type", and a compiled program and the JS target printed `false`. `Red < Green` written directly was
already an error, and so was the call when `lt` said `when Ord(t)`.

Cause: `<`, `<=`, `>`, `>=` and `compare` raise an `Ord` constraint on their operand type. Inside
`lt` that type is a variable, so the constraint could not be checked at the end of `lt` and was
dropped. Nothing carried it to the caller.

`Hash` had the same hole and a fix: `lift_pending_constraints` (`lib/typecheck/typecheck_env.ml`)
moves a pending constraint on a generalized variable into the function's scheme, so every call
site checks it. It was limited to the interfaces in `inferred_scheme_ifaces`, which held `Hash`
only. `Ord` is now in that list. The change is that one line.

What it covers: a top-level `fn`, a local `fn`, a lambda bound with `let`, and any number of
wrappers between the comparison and the concrete type. A type that has `Ord` (`Int`, `Float`,
`String`, a tuple of those, a type with `derive Ord`) is accepted as before.

What it does not cover: `Eq`, `Show` and user interfaces are still not inferred. `==` on a type
without `Eq` has a structural answer on every backend, so it is not the same bug.

Tests: `test/test_compiler.ml`, the three "inferred Ord constraint" cases beside the `Hash` ones;
`test/errors/missing_impl_12.march` pins the message and its `derive Ord` fix. Reference:
`specs/lang/interfaces.md`, "A generic function that compares".

Found while proving the `LWWRegister` merge laws (`specs/todos/2027-01-01-lww-register-ties.md` on
the CRDT branch): `merge` compared values with `<` at a type variable.
