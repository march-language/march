# Reflection encoder gaps: tuple returns and tuple-typed record fields (2026-11-30)

The first item of `specs/todos/2026-10-31-reflection-encoder-gaps.md` (a tuple-typed return
binder, and a reflected call over a tuple-typed record field). The two items left are listed
in the todo.

## The gaps

- `fn mk(x : Int) : {(Int, Int) | Tuple.first(_) == x} do (x, 0) end` was
  `unreflectable-subject`: `return_refine_ext` had no tuple arm, so the contract fell to the
  induction path, which has nothing to say about a tuple.
- Narrower than the todo said: a tuple literal that names a variable, `need(x, (x, 0))`
  against `{(Int, Int) | fst(_) == x}`, did not reflect as an argument either (a variable `q`
  did). `reflect_scalar` had no tuple arm and fell to a translator with no variable resolver.
  This is also what a tuple return's tail looks like.
- `type Box = { v : {(Int, Int) | Tuple.first(_) > 0} }` was `unreflectable-predicate` at
  every construction, even `{ v: (1, 0) }`: the termination graph collected the call sites
  of refinement predicates from function signatures only, so `Tuple.first` in a type's field
  never resolved to its logic symbol.

## What changed

- **Tuple returns (`refine_post.ml`, `refine_check.ml`).** `return_refine_ext` gives a tuple
  return the marker `$Tup<n>`. `check_fn_post_verdict_core` sends it to the new
  `check_tuple_post`, which runs the walk (`post_walk_verdict`), not the engine (which would
  read `$Tup<n>` as a record sort). The walk checks each tail as a value of the tuple's
  instance sort, as for a tuple-typed parameter. It is proved iff every tail is. A violated
  tail is reported as `return_refinement_violated` (with an interpreter witness when one
  confirms it). Anything else is a skip, with the walk's own reason. `post_walk_verdicts`
  carries the per-tail verdicts back from the walk.
- **Tuple literals (`refine_resolve.ml`).** `reflect_scalar` reflects `(a, b)` at a `$Tup<n>`
  sort as the tuple constructor over its components, each at its own component sort. A
  component with no translation (a call with no contract) is a fresh constant nothing
  constrains. That is sound both ways: a proof holds for every value of it, and `check_call`
  reports a violation only when the negated goal is valid.
- **Callers (`refine_scope.ml`, `refine_resolve.ml`).** `return_refine_sorted` reports a tuple
  return at `$Tup<n>`, so a proved tuple contract travels. Only `reflect_scalar` stands it up,
  at the instance sort the position expects. The let-scope arm, which would take `$Tup<n>`
  for a measure sort, declines it.
- **Field refinements (`refine_term.ml`).** Record field types and variant argument types are
  walked for predicate call sites like a signature's, with the type's sibling field names
  bound as values.

## Verification

| Check | Result |
|---|---|
| `reflect-stdlib-sweep` encoder-gaps cases (4): a tuple return proved / violated (with `return_refinement_violated`) / proved with an opaque component; a tuple literal argument proved / violated; a proved tuple return used by callers (proved, violated, and `Tuple.first(mk(y))` in an Int return proved); a tuple-typed field's `Tuple.first(_) > 0` proved / violated / proved from a refined parameter | every case skipped on main (`unreflectable-subject` / `unreflectable-predicate`) → GREEN, 43/43 in the group |
| `scripts/affected.sh --run --full` (refinecheck, compiler, errors, must-reject corpus, refine oracle) | see the PR |

## Left for later

- A tuple or record bound by `let` and then passed (`let q = (x, 0)` then `need(x, q)`) is
  still not carried to the call: the laundering channel records only applications. Records
  have the same gap on main.
- An unconstrained tuple argument against a predicate with a reflected call files
  `unreflectable-predicate` (stage 1's reason) where `unconstrained-subject` would be more
  accurate. It is a skip either way.
