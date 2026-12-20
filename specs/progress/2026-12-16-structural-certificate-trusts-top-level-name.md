`[P2]` The structural certificate trusts a top-level value spelled like a pattern component

Found 2026-12-16 while fixing the lemma `let` quirks
(`specs/progress/2026-12-16-lemma-checker-let-quirks.md`). Unsound: a function that loops
is certified.

```march
mod M do
  type G = ZMsg(Int, G) | ZEnd
  let k = ZEnd
  fn f(g : G) : Int do
    match g do
      ZMsg(_, k) -> f(k)
      ZEnd -> f(k)        -- this `k` is the top-level one
    end
  end
  fn main() : Int do f(ZEnd) end
end
```

`march --check --termination-report` says `term A structural … f … cert=structural`, and
`f(ZEnd)` calls `f(ZEnd)` for ever.

Cause: `Refine_encode.structural_subvars` returns a set of NAMES. `k` is bound once in the
body, structurally, so it is in the set; `Refine_term.certify`'s `edge_ok` then accepts any
call argument spelled `k`, also in the arm where no local `k` is in scope and the name is
the module's. The set's own rule ("every binder of the name in the body must be
structural") counts binders in the body only. The same by-name test serves the induction
hypothesis and the measure gate, so a lemma of this shape would be admitted too.

Not run on a build of the base commit; by reading, the by-name path is unchanged since
before 2026-12-16 (that day's change only added a second, scope-aware accept path).

Fix direction: `Refine_encode.structural_arg_occurrences` (added 2026-12-16) already
answers per occurrence, by lexical scope, and says no here. Make it the only rule in
`edge_ok` and move the other consumers of the by-name set to it; or, as a smaller step,
have the by-name set drop a name that is used where no binder of it is in scope.

Done when the program above is `unproved`, with a test.

## Fixed (2026-12-20)

Reproduced on the branch's base: `term A structural … cert=structural`. Took the smaller
step the todo names: `Refine_encode.structural_subvars` now also drops a name that the body
USES where no binder of it is in scope (a lexically free use: a module-level value, a
function). Same binder forms and scopes as its own pass; a form it misses can only make a
use look free, which drops the name, the safe side. Every consumer of the by-name set (the
termination certificate's `edge_ok`, Tier 2's induction hypothesis, the element-return
hypothesis, the `@[measure]` gate) gets the narrower set. The scope-aware
`structural_arg_occurrences` path in `edge_ok` still accepts each occurrence whose referent
really is a component, so a name bound structurally in one arm and used free in another
is still trusted where it is bound.

The program above now reports `cert=unproved:no-int-parameter` (no structural argument;
no Int parameter for a metric). Tests in `test/test_refine_term.ml`
(`termination-structural`): `toplevel_name` (unproved) with a control that binds `k` in
both arms (still structural), and the same shape as an `@[measure]` (now
`invalid_measure`, "is not structurally recursive"). Both new cases failed before the fix.
