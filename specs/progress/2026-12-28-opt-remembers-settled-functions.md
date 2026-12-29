# The optimiser skips functions it already finished (package C3b)

Package C3b of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`. Output unchanged; numbers in
`specs/plans/audits/2026-12-28-tir-dev-build-profile.md`.

`Opt.run` runs nine passes up to five times. On forgepm 133 of 5,778 functions change in round 3 and
1 of 5,726 in round 5, but every round walked all of them again: about 0.6 s per round.

**A memory instead of a changed set.** `lib/tir/fn_memo.ml` keeps, per pass, the function VALUE the
pass last left alone. If the function is still that value (`==`), the pass skips it. TIR has no mutable
field, so the same value has the same answer; a rewritten function is a new value and stops matching by
itself. There is no list of changed functions to maintain, and so none to forget to update.

- `Join_points`, `Known_call`, `Cprop`, `Fold`, `Simplify`, `Fusion.run_struct` and DCE's
  let-removal use it directly (`Fn_memo.map_fns`): whether they change a function depends on that
  function alone. `Fold` and `Simplify` also ask whether the module defines its own `not`, which DCE
  can drop between rounds, so they keep one table per answer.
- `Inline` and `Single_use_inline` depend on the other functions too. They keep each function's own
  part (size, purity, the names it calls) and redo the module part every round. A function that calls
  no candidate is not walked.
- Nothing is kept outside `Opt.run`.

**DCE was quadratic.** At every `let`, `dce_expr` computed the free variables of the whole rest of the
body to ask whether one name was in it. `Dce.dce_into` carries one table of free names up the walk.
`Dce.reachable_table` reads the same one-walk table, and `Purity.impure_fns_of_module` spreads
impurity along caller edges instead of scanning the module until nothing changes. Every caller of
`Dce.prune_unreachable` gains (the early and final prunes, the capability attribution).

Tests: `test/test_opt_memo.ml` (suite `codegen`, group `opt-memo`). It runs the replaced algorithms
against the new ones on 2,500 random modules in which nearly every binder shadows another, and
`Opt.run` with and without the memory. The first version of `dce_into` failed it: a right-hand side
can become a scalar literal only after its own dead binding is gone. No program of the IR corpus, nor
forgepm, has that shape.
