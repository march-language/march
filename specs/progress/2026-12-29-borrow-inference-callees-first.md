# Borrow inference visits callees first

Borrow inference was the largest single TIR pass: 0.6 to 0.7 s of a forgepm dev build. It went over the
whole module until no parameter's mode changed, in the module's own order. An owned parameter at the
bottom of a call chain then moved up about one caller per round, and forgepm took 9 full rounds.

Now (`lib/tir/borrow.ml`, `infer_module`):

- **Callees come before callers**, in the order of the call graph's components, which the pass already
  computed for the loop-carried rule. The first round settles almost everything.
- **The rounds after the first visit only functions with a callee whose modes changed.** The inference
  still ends only after a round over every function that changes nothing. So a revisit that this shortcut
  missed costs one more round. It cannot leave a wrong mode, which would be a use-after-free. That risk is
  why `specs/plans/2026-12-21-compiler-speed-parallel-plan.md` §4.1 had put off a worklist.
- The loop-carried rule looks only at functions that call into their own cycle: 1,463 of 6,888.

The answer cannot depend on the order: every rule asks only whether a parameter is no longer borrowed, so
one flip can enable others and never prevents one.

## Measured

forgepm at `0ace563`, a one-string edit, 4-core Linux cloud machine, old and new compiler in turn:

| | before | after |
|---|---|---|
| `Borrow.infer_module` alone, median of 7 | 671 ms [580–779] | 219 ms [212–227] |
| `perceus` stage of `--timings` (it includes this pass), 6 builds each | 1.60 s [1.47–1.88] | 1.11 s [1.04–1.24] |
| all TIR stages | 6.66 s [6.21–8.21] | 5.90 s [5.74–6.94] |

About 0.5 s is this change; the rest of the TIR difference is noise.

## Checked

- `scripts/oracle-base.sh ir`, dev and `--opt 2`: identical over 659 programs. The same comparison does
  report a difference for an inference that is made to stop after one round.
- forgepm: identical borrow map and identical LLVM IR.
- `test/test_eval.ml`, `borrow_inference`, "fixpoint in any function order": the map is closed under the
  ownership rules, and the same for 22 orders of the module's functions. It fails if the inference stops
  after one round.

This is step R4a of `specs/plans/2026-12-29-resident-compiler-plan.md`. Experiment S2 had suggested caching
the pass between builds. That would have saved less, and only on a rebuild.
