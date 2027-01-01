# `[P2]` A generic function that calls a bounded one does not need the bound

```march
interface Sp(a) do fn sp : a -> String end
impl Sp(Int) do fn sp(x) do "i" end end
fn f(x : a) : String when Sp(a) do sp(x) end
fn g(x : a) : String do f(x) end
g("s")          -- typechecks; there is no `impl Sp(String)`
```

`f("s")` is refused. Through `g` the constraint lands on `g`'s own type variable.
`lift_pending_constraints` (`lib/typecheck/typecheck_env.ml`) puts only `Hash`
into an inferred scheme (`inferred_scheme_ifaces`), and `discharge_constraints`
skips a constraint on a variable, so it is lost. The order of the functions does
not matter. The same goes for `Num`: `fn dbl(x) do x + x end` accepts a String.

**Fix idea.** Lift every interface constraint, or ask an annotated function to
declare the bound. Both can refuse programs accepted today: run
`scripts/oracle-base.sh types` and the stdlib.

## Fixed 2027-01-01

The bound is inferred (the owner's choice; the other option was an error that asks for the `when`
clause). `lift_pending_constraints` lifts every class constraint on a variable the scheme quantifies:
any interface, and the `Num` constraints of the arithmetic operators. It was limited to `Hash`
(`specs/progress/2026-12-18-hash-constraint-missing-in-set-and-wrappers.md`), which left the wider
rule as a decision to take.

The lifted constraint has a variable of its own. It used to share the body's, and
`discharge_constraints` defaults an unresolved `Num` variable of the body to Int. In
`fn num(x) do let _ = x + x; sp(x) end` the bound `Sp` would then have been asked of Int at every call.

What is refused now and was accepted before is a call at a type without the impl. Those programs
did not work in general: `<` stopped at run time ("no `Ord` implementation for this type") and
`compare` failed to compile. `==` and `show` fell back to the structure of the value, so a program
that used them through a generic function on a type without `derive Eq` or `derive Show` has to add it.

`println` and `IO.inspect` called `show` in their bodies, so they would have refused every value
without `Show`. They call `to_string` now, as `debug`, `str` and the prelude's `inspect` did: it uses
`impl Show` where there is one and the structure elsewhere, so the output is the same.

Still open: a bound on a type built from the variable
(`specs/todos/2027-01-01-inferred-bound-on-a-container-of-a-type-variable.md`).

Tests: `inferred user bound through wrappers`, `inferred Eq, Ord and Num bounds` and
`inferred bound survives Num defaulting` in `test/test_compiler.ml`.
