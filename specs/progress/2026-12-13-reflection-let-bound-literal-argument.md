`[P2]` Refinement reflection: a `let`-bound tuple or record, then passed (2026-12-13)

One item of `specs/todos/2026-10-31-reflection-encoder-gaps.md`. That todo stays open for its
other two items (a parametric record's field read directly in a predicate, and `uses:` when a
stage-2 query assumed nothing).

## Symptom

```march
fn need(x : Int, _p : {(Int, Int) | fst(_) == x}) : Int do x end
fn ok(x : Int) : Int do
  let q = (x, 0)
  need(x, q)          -- skip: unreflectable-predicate
end
```

`need(x, (x, 0))` proved, but the same value through a `let` was skipped. So was `_ == q`
(`unconstrained-subject`) and a record (`let r = { a: x, b: 0 }` then `needr(x, r)`,
`unreflectable-subject`). A wrong value (`let q = (x + 1, 0)`) was skipped too, not reported.

## Cause

The checker records `let` bindings in its laundering table (`lets` in `Refine_check.visit`),
but only applications, lambdas and tuple projections of a call. A `let`-bound literal was not
recorded, so at the call `q` was just an unknown name.

## Fix

- `Refine_check.is_let_value`: a tuple or record literal whose leaves are variables, literals
  and `+`, `-`, `*`, `negate` on them. Its value is the literal itself.
- `visit` records `let n = <such a literal>` in `lets`, unless the literal names `n`.
- At a call to a refined function, `let_value_arg` reads an argument that names such an entry
  as the literal. Only the precondition check (`check_call`) sees the substitution.

Soundness rests on `launder_shadow`: an entry is dropped when its own name or any name it
mentions is rebound (a later `let`, a lambda parameter, a `match` binder). An alias
(`let q2 = q`) copies the entry forward through the existing alias rule.

The other readers of `lets` match only applications, lambdas and `$tuple_proj` entries, so a
literal entry passes them by.

## Tests

`test/test_refine_stdlib_sweep.ml`, `encoder_gaps` (group `reflect-stdlib-sweep`): "a
let-bound tuple or record literal is checked as the literal". It checks a proved and a
violated case for a tuple through a reflected function, a proved `_ == (x, 0)`, and a proved
and a violated record. It also checks that no stale value is used: after `let x = x + 1`,
inside a lambda whose parameter is `x`, and after `q` is rebound (violated by the new value).

`specs/lang/refine/check_refine.sh`: 20 violated, 0 failed.
