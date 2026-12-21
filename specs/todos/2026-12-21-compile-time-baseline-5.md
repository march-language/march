# `[P2]` Collect compile-time baseline 5 (forgepm, test mode) (2026-12-21)

M1 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`. The harness is ready
(`specs/progress/2026-12-21-compile-time-bench-forgepm-test-corpora.md`); the numbers are not
taken. Baseline-4 §12–§17 used a compiler from 2026-12-02 and are stale.

Blocked on:

1. **M0**: a forgepm that current `main` compiles. On 2026-12-21 `forge build` of forgepm
   `87e9e2c` fails in its dependencies (conduit `cap_ceiling`, bastion and depot
   `call_not_a_request`).
2. **Q1** (`feat/compile-dev-default-opt0`) merging, since it changes what a dev build is and
   edits the same script.

Then:

```
scripts/compile-time-bench.sh --opt 0 --corpus forgepm --forgepm-dir ~/code/forgepm
scripts/compile-time-bench.sh --opt 0 --corpus test
scripts/compile-time-bench.sh --opt 0 --corpus topology
```

- The three forgepm edit recipes have only been applied to forgepm's text, never compiled.
  If one does not compile, fix the recipe (the sites are in the script header), not forgepm.
- Check that `edit_sig` and `edit_type` report `miss`, not `tir-hit`: an edit the optimiser
  removes measures nothing.
- Write `specs/plans/incremental-codegen-cas-baseline-5.md`, stating which of check and
  compile is longer (the summary's last lines) and the forgepm and dependency commits used.
