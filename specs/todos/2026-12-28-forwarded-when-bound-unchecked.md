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
