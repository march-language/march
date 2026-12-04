# CI: the macOS `test` job runs run_stdlib and run_compiler groups in parallel (2026-12-04)

## What the macOS job spent its time on

`test (macos-26, all)` is the longest OS-specific job: 51 and 72 min on the last two
main runs (Test step 48 and 67 min). Rebuilt from the job logs (each suite's start is its
"Test Successful in N s" timestamp minus N), on the faster run:

- 0-17 min: no alcotest suite reports. Dune's three job slots (3-core runner) build the
  test executables and ~420 `march --compile` fixture builds (397 of them `test/native`).
- 17-37 min: the suites, the box CPU-bound (`upgrade-from` alone runs 3 cases at a time).
- 37-48 min: only `march-stdlib` (one process, 19.4 min, started at 28.7) and
  `march-compiler` (one process, 11.3 min, started at 35.9) left. One core idle; the last
  minute, two.

The slow run had the same shape: `march-stdlib` 24.0 min (43.2-67.2),
`march-compiler` 13.9 min (53.2-67.1).

## Change

- `test/run_stdlib.ml` and `test/run_compiler.ml` call `Test_helpers.run_groups` instead of
  `Alcotest.run`. Unset `MARCH_TEST_PROCS` (every local run, and every Linux shard, which
  does not set it for these suites) it is `Alcotest.run`, as before.
- `run_groups` takes `?first`: group names to hand out before the rest. Both suites have
  a few heavy groups late in their list, and a heavy group handed out last is the whole
  tail. A name that matches no group fails at start (checked: a misspelt name raises
  `run_groups ~first: no such group: ...`).
- `ci.yml`: the macOS shard runs `MARCH_TEST_PROCS=2 MARCH_CI_SKIP_OS_INDEPENDENT=1 dune
  runtest`. In that job only run_stdlib and run_compiler read the variable (run_authority
  keeps no groups on macOS; refinecheck, captures and the LSP suites are disabled there).

## Measured (4-core Linux container, z3 4.16.0)

Group times, one process per group:

| suite | serial | 2 procs, list order | 2 procs, heavy first |
|---|---|---|---|
| run_stdlib (79 groups) | 757 s | 421 s (sim.) | 327 s (run under dune) |
| run_compiler, macOS groups (12) | 577 s | 331 s (sim.) | 258 s (run under dune) |

run_stdlib: `adversarial-regressions` ~282 s and `https server (compiled, end-to-end)`
~266 s are 72% of the suite; nothing else is over 70 s. run_compiler (macOS groups):
`cap_sandbox_runtime`, `link_deps`, `compile_ll_race`, 115-155 s each, 9th/10th/12th in list
order.

Under `MARCH_CI_SKIP_OS_INDEPENDENT=1 MARCH_TEST_PROCS=2 dune build
@test/runtest-run_compiler @test/runtest-run_stdlib`: all 12 compiler groups pass; stdlib
fails only `adversarial-regressions` case 51 (a `MARCH_SANITIZE` build: this container has
no `sanitizer/common_interface_defs.h`), which fails the same way on unchanged main.

## Expected effect, and what it does not fix

The runner is CPU-bound for most of the job, so this mainly fills the idle tail. Estimate:
3-4 min off the fast run, ~3-5 off the slow one. It adds no job-minutes (same runner).

Not done here, for a separate decision:
- The 17 min before the first suite is mostly fixture compiles. ~0.5 s of every compile is
  the refinement checker's stdlib prewalk: `2026-12-04-refine-check-fixed-cost-per-compile.md`.
- Running less on macOS (precedent: `keep_os_sensitive`, 2026-11-02). The biggest
  candidates by macOS process time: `upgrade-from` (7 cases, ~35 process-min, all through
  the same dlopen reload path), `build_check` 6 min, `march-dep-grants` 4 min,
  `march-eval` 4 min.

## Also: refinecheck starts its heaviest groups first

The Linux `refinecheck` shard (48-64 min Test step, already `MARCH_TEST_PROCS=$(nproc)`)
had the same tail: in list order `reflect-lemma` (14-20 min on CI) was handed out ~34 min in
and finished last, alone. `test/test_refinecheck.ml` now passes `~first` with the five
slowest groups (`audit-baseline`, `reflect-lemma`, `reflect-unfold`, `reflect-report`,
`infer-apply`). From a full local run's group times (227 groups, 7396 group-seconds, 4
processes): 2071 s in list order, ~1857 s heavy first (lower bound 1849 s). Checked that
the four children started first are those groups.
