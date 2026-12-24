# Limits of loop reflection (Int recursion and capturing helpers)

**Filed:** 2026-12-24, with `specs/progress/2026-12-24-refine-loop-reflection.md`.

1. **A call in ordinary code does not start the metric search.** Only a predicate, a lemma in the
   program's own files, or a lemma those files call is a root. `fn six() : {Int | _ == 6} do
   repeat_sum(2, 3) end` leaves `repeat_sum/go` unreflected (`R2`), so the postcondition is
   skipped. Rooting on every call from the program's files would search stdlib loops in programs
   that never reason about them; a narrower rule (calls in a function that has a refinement to
   prove) is the likely answer.
2. **Each metric found costs one more check of the module.** A program whose predicates use
   `DateTime.from_timestamp` goes from about 8 s to about 20 s in a slow container. This is the
   late-certificate rerun of `specs/todos/2026-12-23-refine-late-certificate-reruns-whole-check.md`;
   fixing that fixes this. Caching the metric found (by function digest) would remove the search
   itself.
3. **The capture rule is narrow.** Still `R1:captures`: a helper that reads a `let`-bound value,
   a helper nested in another helper, a helper defined after the first statement, a helper of a
   function with several clauses, a guard or a refined parameter, and a capture of a type other
   than `Int`, `Bool`, `String` or a list of those.
4. **A nested helper has no name in a lemma.** `repeat_sum/go` cannot be written, so an inductive
   law about a loop still needs the loop at top level. `DateTime` was refactored for this reason.
5. **The reach used for demand is a call graph, so it over-reaches through interface dispatch.**
   A program with any predicate call can trigger the search for an unrelated stdlib helper
   (`Decimal.pow10/go` was seen). The result is correct, only slower.
6. **`--termination-report` does not show a metric the plain check found.** It runs its own
   search and prints its own result; `--reflect-report` shows the function as reflected.
7. **Candidates.** `0 - x` for a parameter that grows toward zero is not a candidate, so such a
   loop needs `@[decreases]` or a rewrite to count down (`DateTime.find_year_bwd` was rewritten).
