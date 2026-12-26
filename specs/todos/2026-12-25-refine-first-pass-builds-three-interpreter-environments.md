# The first refinement pass builds three interpreter environments

**Filed:** 2026-12-25, from the second A2 profile
(`specs/progress/2026-12-25-refine-stage-fixed-work.md`).

A program with a lemma proved by reduction (`@[by_reduction]`, `Lemma_reduce`) and a refuted
call the witness confirms evaluates the whole program three times in its first refinement pass:

1. the witness builds its environment for the first candidate (`Witness.module_env`);
2. the first reduced lemma builds `Lemma_reduce`'s own environment, from the lemma-erased
   module and under its stricter guard. `Eval.eval_module_env` writes the interpreter's global
   dispatch tables, so this build sets `Witness.env_state` to `` `Unset ``;
3. the next witness candidate builds the witness environment again.

Each build is about 0.3 s on forgepm (about 21 000 decls), so 0.3 s of a 5.9 s stage is
the repeated one. The second pass no longer builds any of them (2026-12-25: `Lemma_reduce.restart`,
`Witness.invalidate`).

Not done, because the cheap fix is not an identity. Building `Lemma_reduce`'s environment before
the witness's first one would leave two builds, and the witness could be charged the skipped
build exactly (`Witness.invalidate`). But the lemmas reduced between steps 2 and 3 today run
against dispatch tables registered from the erased module; after the reorder they would run
against the witness's tables, from the module with its lemma calls still in. A reduction that
reaches an `impl` method which calls a lemma would use more fuel, and could now end in
"reduction limit exceeded". Lemmas reduced after step 3 already run that way today, so the
order of declarations already decides which tables a lemma sees.

To decide: either `Lemma_reduce` reduces against tables it owns (the interpreter would need its
dispatch tables saved and restored around a build, about 40 `Hashtbl`s in `lib/eval/eval.ml`),
or the witness also evaluates the erased module, which makes one environment serve both.
`Eval.eval_module_env` itself is the other half: its `DMod` arm scans the whole inherited
environment once per module (`is_own_key`, `List.remove_assoc` per function). The three
builds are 11% of the stage after this change.

Guard: `test/test_refinecheck.ml` group `refine-pass-memo` (the budget left to the witness is
compared against the run without reuse), `scripts/oracle-base.sh refine`.
