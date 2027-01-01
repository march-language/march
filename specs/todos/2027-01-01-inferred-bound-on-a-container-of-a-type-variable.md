`[P3]` # A bound on a type built from a type variable is not inferred

**Filed:** 2027-01-01, left open by `specs/progress/2026-12-28-forwarded-when-bound-unchecked.md`.

```march
interface Sp(a) do fn sp : a -> String end
impl Sp(List(a)) when Sp(a) do ... end
fn wrap(x) do sp([x]) end
wrap(P(1))          -- typechecks; there is no `impl Sp(P)`
```

The body of `wrap` raises `Sp(List(a))`. `lift_pending_constraints`
(`lib/typecheck/typecheck_env.ml`) lifts a constraint on a bare variable only, and
`discharge_constraints` accepts `Sp(List(a))` because the impl for `List(a)` matches, without asking
for `Sp(a)`.

**Fix idea.** Reduce the constraint by the impl that matches it, before lifting: `Sp(List(a))`
becomes `Sp(a)`, by the bounds of `impl Sp(List(a)) when Sp(a)`. Lifting `Sp(List(a))` as it is would
not do: in an annotated function that calls itself at `List(a)` the constraint grows on every
round of `close_group` (`typecheck_early.ml`), which then never ends.
