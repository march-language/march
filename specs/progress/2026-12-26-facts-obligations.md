# Facts: refinement obligations and lemmas

**Landed:** 2026-12-26.

`march facts --obligations` and `forge facts --obligations` print
`obligation ID F KIND VERDICT LINE`, one for each contract the refinement
checker looked at in the user's code. `lemma F` is always printed. With them a
rule can ask which functions reach a contract that is not proved.

## Decisions

- **Behind a flag, and collected on demand.** The facts cost a z3 run. Rules
  that mention `obligation` (`forge facts --rules`, or `rules.dl` in
  `forge check`) get them without the flag. Without that, such a rule would
  find no facts and look satisfied.
- **No solver is an error.** Every obligation would be `skipped` otherwise.
- **A violated contract is a fact, not a failure** of `march facts`. The
  command reports.
- **`F` is the innermost declaration around the obligation**: a function, an
  impl method or an actor's handler. `at` now covers the last two as well.

`forge/test/test_facts.ml` requires the totals per verdict to equal
`--refine-report`, and each obligation to carry the right function and line.

What is left of the plan is `specs/todos/2026-12-26-facts-actors.md`.
