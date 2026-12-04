# CI: refinecheck starts its heaviest groups first; macOS fan-out tried and dropped (2026-12-04)

## Landed: `run_groups ~first`, used by test_refinecheck

`Test_helpers.run_groups` takes `?first`: group names to hand out before the rest. It only
reorders; a name that matches no group fails at start (checked: a misspelt name raises
`run_groups ~first: no such group: ...`).

The Linux `refinecheck` shard (48-64 min Test step, `MARCH_TEST_PROCS=$(nproc)`) handed its
groups out in list order, and `reflect-lemma` (14-20 min on CI) came ~34 min in and finished
last, alone. `test/test_refinecheck.ml` now passes the five slowest groups as `~first`
(`audit-baseline`, `reflect-lemma`, `reflect-unfold`, `reflect-report`, `infer-apply`).
From a full local run's group times (227 groups, 7396 group-seconds, 4 processes, z3
4.16.0): 2071 s in list order, ~1857 s heavy first (lower bound 1849 s). Checked that the
four children started first are those groups.

## Tried and dropped: run_stdlib / run_compiler in two processes on macOS

`test (macos-26, all)` (51-72 min on main) ends with ~11 min where only `march-stdlib`
(one process, 19-24 min) and `march-compiler` (one process, 11-14 min) run. Rebuilt from
the job logs (start = "Test Successful in N s" timestamp minus N): the first ~17 min is
the test executables and ~420 fixture compiles, 17-37 min the suites with the 3-core box
CPU-bound, then the tail.

PR #1415 ran both suites through `run_groups` with `MARCH_TEST_PROCS=2` and their heavy
groups first (locally: run_stdlib 757 s -> 327 s, the macOS run_compiler groups
577 s -> 258 s). On CI (run 47330229064):
- Test step 62.8 min: inside main's 48-67 min range, no visible gain. march-stdlib 17 min,
  march-compiler 10 min, but the box had no idle CPU to give them.
- `https server (compiled, end-to-end)` case 9 (`w_upgrade_behind_slow_reader`, a 16 MiB
  TLS read under a 20 s deadline) timed out. The group took 723 s against ~266 s on a
  4-core box: started at once beside `adversarial-regressions` in the busiest part of the
  job, it was starved.

So the macOS job is CPU-bound, not tail-bound: fanning out moves work, it does not remove
it, and it puts the deadline-based HTTP cases under more load. Reverted. Shortening this
job needs less work on it:
- ~0.5 s of every compile is the refinement checker's stdlib prewalk
  (`specs/todos/2026-12-04-refine-check-fixed-cost-per-compile.md`); the job runs ~450
  fixture compiles before its first suite, and the suites compile hundreds more.
- Running less on macOS (precedent: `keep_os_sensitive`, 2026-11-02). Largest by macOS
  process time: `upgrade-from` (7 cases, ~35 process-min, one dlopen reload path),
  `build_check` 6 min, `march-dep-grants` 4 min, `march-eval` 4 min. A coverage decision.
