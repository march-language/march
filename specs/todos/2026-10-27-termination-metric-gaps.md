`[P3]` Termination metrics: the gaps phase 2 left

Filed 2026-10-27 by phase 2 of `specs/2026-10-26-termination-checking-design.md`
(`specs/progress/2026-10-27-termination-phase2.md`). Each gap makes the checker say
"unproved" (or reject an annotation) where a proof exists; none can make it say "proved"
wrongly.

- **A multi-head function's metric cannot name its parameters.** Desugaring merges
  `fn f(0) … fn f(n) …` into one clause over `__arg0`, so `@[decreases(n)]` on it is
  `invalid_decreases` ("`n` is not a parameter of `f`"). Either resolve a metric name
  against every clause's own binder at that position, or document `__arg0`-free
  spelling. Probe: `fn p3(n : Int) : Int when n > 0 do p3(n - 1) end` plus a fallback
  clause.
  Tried 2026-12-16 and stopped; the name is only half of it. Rewriting the metric's
  `n` to the merged `__arg0` in `Desugar.desugar_fn_def` (a name bound as a plain
  parameter at exactly one position across the clauses) makes the annotation
  accepted, but the obligation is then `$c_n - 1 < $c___arg0` and stays
  `not-decreasing`: the checker does not know that the arm's `n` IS `__arg0`. The same
  gap without any multi-head function: `@[decreases(a)] fn g(a : Int) do match a do
  k when k > 0 -> g(k - 1) … end end` is unproved, while `let k = a` in place of the
  match proves. So the real fix is in `Refine_check.visit`'s `EMatch` arm: a `PatVar`
  arm on a variable scrutinee (and a `PatTuple` of `PatVar`s on a tuple of variables,
  which is what the merge builds for arity > 1) must bind like `let k = a`. With that,
  the desugar rewrite is enough, but its warnings then print `__arg0`
  (`termination_unproved` names the metric), which needs a display name too. Renaming
  the merged parameter to `n` instead is unsafe: a clause that does not bind `n` may
  read a top-level `n`.
- **A recursive call in a match-arm guard is never reached.** `Refine_check.visit`
  does not walk an arm's `when` guard, so its termination obligation is never
  discharged and the SCC is `unproved:not-decreasing` ("the checker did not reach this
  call"). Fail-closed by design (test "a call the walk never reaches"); walking guards
  would also check their preconditions, which is a refinement change of its own.
- **Division in an argument reflects only through inlining.** `Refine_resolve.reflect_scalar`
  has no `/`/`%` arm, so an actual `n / 2` is unreflectable as a call argument. Phase 2
  inlines plain Int arithmetic into the predicate (where `smt_of` reads `/` by a literal);
  an argument mixing arithmetic with a field or call still goes through
  `reflect_scalar` and skips.
- **A metric whose parameter is rebound before the call** is `unproved:shadowed`, even
  where the rebinding is harmless (`let n = n` ). Renaming the entry value apart, as
  `Refine_post.rename_free` does for returns, would prove those.
- **A model can be missing on a warm cache.** The counterexample in
  `termination_unproved` comes from the solver's model; a VC answered from the cache
  without one prints the warning with no `e.g.`. Not observed in the tests, which pass
  cold and warm.
