`[P2]` A named function as a value in a lemma (2027-01-01)

Item 1 of `specs/todos/2026-12-30-lemmas-over-functions-limits.md`, the lemma half.

## What changed

Inside a lemma (its theorem, its parameters' refinements, its body), a function's name written
where a function is expected is now a term of the logic.

- The term is a constant `|fnval:<symbol of f>|` of the function sort (`$Fn`), one per function.
- Its only meaning: each saturated application `apply(apply(c, a), b)` that a query mentions
  gets the equation `apply(apply(c, a), b) == f(a, b)`, a ground instance, and the call
  `f(a, b)` goes on the unfolding frontier like any call the query mentions. No quantified
  axiom. (`fn_value_apps` and `link` in `lib/refinecheck/refine_reflect.ml`.)
- `f` is the named function, or the function a curried wrapper calls:
  `fn g(p..) do fn q -> .. f(p.., q..) end` with the same names in the same order
  (`value_form`). March has no partial application, so every comparator has this shape.
- The name is accepted only when `f` is reflected (the rule for a direct call: pure, total
  by certificate, not `@[opaque]`, no `@[assume]` contract), at top level, not ambiguous, and
  monomorphic. Otherwise no constant is made and the obligation is skipped, with the warning
  `` `f` is not reflected, so this refinement is not checked: it <first blocker> ``.
- A lemma that writes such a name is checked like one that takes a function (`Fn_value.naming`):
  arrow types get the function sort, and it may call the functions defined "for any function".
- A counterexample does not print the constant (`Reflect_state.is_fn_const_name`).

No new trust: no `@[trusted]`, no `@[assume]`, no axiom that is not the function's own reflected
definition. Files: `lib/refinecheck/{reflect_state,fn_value,refine_check,refine_reflect,refine_scope}.ml`.

## Checks

- `test/test_refine_fn_lemma.ml`, group `reflect-fn-lemma`, two new cases. Proved:
  `app2(icmp, a, b) == (a < b)`, `twice(inc, x) == x + 2`, a law for every function applied to
  `icmp` in a lemma body. Not admitted: the same theorems with `gcmp` or `dec` (refuted with a
  counterexample), a law for `icmp` called to prove one about `gcmp`, and names of functions with
  an effect, without a certificate, `@[opaque]`, with `@[assume]`, a wrapper that swaps or
  computes, a lambda with and without a capture, and an effectful name in a lemma body (L3).
- One existing case changed on purpose: `named_value` in "nothing but congruence is known of a
  function parameter" (a lemma whose body passes the reflected `h` to another lemma) was
  expected to be refused, and is now expected to prove.
- The manifest digest covers a named function. Experiment on a copy of the stdlib: a lemma in
  `hamt.march` whose theorem names `Math.digest_w` (a wrapper in `math.march`) got another
  digest after a one-line change to `math.march`; a lemma beside it that reaches no `Math`
  kept its digest. The graph already had a `Reference` edge for a name in a body
  (`Refine_term`), and a theorem's names are predicate sites.
- `--emit-lemma-manifest` with the change proves the same 4031 stdlib lemmas as before.

## Limits (recorded in the todo)

- A call one level down is unfolded only when its branch is decided, as for any call:
  `app(mxw, a, b) >= a` with `mx` an `if` needs the call in the theorem, a case split, or fuel.
- Only in lemmas. A function that names another in its own body is still not reflected.
- A polymorphic target, and any polymorphic function at `String`, are still refused.

## Follow-up, same day

Two cases the first commit missed, found when the `Map` laws for `Map.str_cmp` were written:

- **A lemma that names a function gave its callers no fact.** The fact of a lemma call is the
  theorem with the arguments in place of the parameters, and a theorem with any other free
  name is not instantiated (`classify_pred` in `lib/refinecheck/refine_encode.ml`). A named
  function is not a free value: it is the same constant at every call, so it is now left in
  place.
- **A lemma that takes a function could not also name one** (`Fn_value.rewrite_fn` looked for
  names only in a lemma with no function parameter).

Test: group `reflect-fn-lemma`, "a lemma that names a function gives its fact to a caller":
an induction over a list of pairs whose every step is the fact of such a lemma; the same
induction without the call, and a false theorem, are not admitted.

