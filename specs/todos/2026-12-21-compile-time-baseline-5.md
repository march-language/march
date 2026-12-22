# `[P2]` Collect compile-time baseline 5 (forgepm, test mode) (2026-12-21)

M1 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`. The harness is ready
(`specs/progress/2026-12-21-compile-time-bench-forgepm-test-corpora.md`); the numbers are not
taken. Baseline-4 §12–§17 used a compiler from 2026-12-02 and are stale.

Blocked on **Q1** (`feat/compile-dev-default-opt0`) merging, since it changes what a dev build
is and edits the same script. M0 is done: forgepm `e91544d` builds on `main` at `3d2ea5ac5`,
and the harness ran all five scenarios on it once (the progress file has that run; the
recipes compile and each edit is a `miss`).

Then, on a machine quiet enough to mean something, from a detached worktree of forgepm `main`
(not a working checkout):

```
MARCH_ENV=test scripts/compile-time-bench.sh --opt 0 --corpus forgepm --forgepm-dir <forgepm worktree>
scripts/compile-time-bench.sh --opt 0 --corpus test
scripts/compile-time-bench.sh --opt 0 --corpus topology
```

- Three runs of the forgepm corpus took about 35 minutes each at load average 50; `forge
  test` is most of that. `--scenarios` limits the set.
- Write `specs/plans/incremental-codegen-cas-baseline-5.md`, stating which of check and
  compile is longer (the summary's last lines) and the forgepm and dependency commits used.
