# Refinement checker: fresh constants and the witness budget per function (2026-11-29)

Prerequisite for leaving the stdlib's bodies out of the final refinement walk
(`2026-11-29-refine-skip-stdlib-bodies.md`): a function's queries must depend on that
function, not on which functions were walked before it. Same pattern as the TIR change in
`2026-11-26-function-local-fresh-counters.md`.

## What was module-wide

| state | reaches | was | now |
|---|---|---|---|
| `Refine_resolve.ret_ctr` (`f$ret<k>`, `f$rec<k>`, `f$len<k>`/`f$set<k>`, `f$dt<k>`, `$quant_result<k>`) | the VC text, so the VC-cache key | one per `check_module` pass (reset to 0 at its start) | restarts at 0 for every top-level decl the walk visits, each impl method, and every scratch walk |
| `Witness.wall_budget` (reductions the witness interpreter may spend confirming counterexamples) | whether a counterexample is confirmed, so diagnostic text | one per module | a fresh budget per top-level decl, impl method and scratch walk |

Both are scoped by `Refine_resolve.with_fn_counters`: save, reset, run, restore. Because the
enclosing values come back afterwards, the prewalk phases and everything after the walk
(`Division_safety`, `Overflow_safety`, ...) see the same values whatever the walk did.

Every other counter that names something in a query is local to one call (`call_post_ctr`,
`post_measure_ctr`, `pat_ctr`, `opaque_ctr`, `dt_counter`, `mapp_ctr`, `wildcard_ctr`, the
`$t2…` counters, the `$str<n>` literal tables, the unfolding literal `count`), and the
reflection instance names are fixed strings (`Refine_encode`: "the VC text is the same in
every run"). Obligations carry no ids.

## Where two functions' constants meet

They do not share a query. A query is built while walking one function. A callee's contract
is instantiated at the call site with a constant minted in the caller's numbering. The walks
that answer a question about another function (`post_scratch_verdict`,
`lemma_scratch_verdict`, through `scratch_walk`) run inside their own `with_fn_counters` scope
and hand back only a verdict. The two-stage reflection discharge already saves and restores
`ret_ctr` around stage 2 (`Reflect_stage.savers`). Nested local functions and lambdas are
walked inside their host's scope and share its numbering, as before.

## Effect, measured against the merge base (bc118e651)

Cold caches, private HOME, fresh cwd per fixture. The baselines are
`scripts/oracle-base.sh`'s; the check halves were run by hand from the same manifests
because the wrapper stalled on a 2-hour `rm -rf` of the types scratch tree at load average
~600:

- `scripts/refine-oracle.sh`: 621 fixtures. All 269,457 per-site verdicts
  (`--refine-report-sites=all`) identical. The `--refine-report` text differed in one
  fixture, `stdlib/swim_driver.march`: a "z3 stopped responding; 1 of 411 queries got no
  answer" warning (10 lines), every count unchanged. Rerun alone, the fixture is identical
  to the baseline: z3 hit its 60 s backstop at load average ~600; not this change.
- `scripts/types-oracle.sh`: 1,099 fixtures, tier 1 (core AST) and tier 2 (13,291
  diagnostic lines) identical.

No verdict and no diagnostic moved; the renaming changes only VC text and VC-cache keys.

Red proofs: each oracle was run over a reduced corpus with a baseline from this commit's
compiler and a check from one whose `was NOT verified here` message was edited. The refine
oracle reported 6 differing lines (120 fixtures); the types oracle 8 changed core-AST fixtures
and 18 diagnostic lines (406 fixtures).

## Test

`test_refinecheck`, group `fn-local-counters`: every VC-cache key (file under
`.march/cas/vc`) a function produces when walked alone is produced again when another
function minting the same kind of constant is walked before it. It fails with the scoping
removed (`with_fn_counters` as plain application).
