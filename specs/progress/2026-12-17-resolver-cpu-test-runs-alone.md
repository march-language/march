# The resolver CPU-budget test runs alone in CI

`[P2]` Test infrastructure. Done 2026-12-17.

## Symptom

`test (ubuntu-24.04, compiler)` went red on #1547 and on release train #1555 with one
failure: `resolver` test "large multi-file MARCH_LIB_PATH check ... completes well under
30s of CPU" took 31.01 s and 30.20 s. The train's re-run passed.

## Cause

Not a slowdown in the compiler. On an idle 4-core box the check takes 18-20 s of CPU on
every main commit sampled back to 2026-11-05 (605f7f607 18.0 s, 3942312df 19.6 s,
bc30e3f80 19.6 s, the release-train merges 19.9-21.3 s). Since 2e7a2e471 (2026-12-15) CI
runs the compiler suite's groups in `$(nproc)` processes, and the CPU time of this one
check grows under that contention until it crosses the 30 s bound.

## Fix

`test/run_compiler.ml` passes `~alone:["resolver"]` to `Test_helpers.run_groups`, so the
group runs after every other group has finished, by itself. It asks for that only when
the group is present: on macOS (`MARCH_CI_SKIP_OS_INDEPENDENT=1`) `keep_os_sensitive` drops
`resolver`, and `run_groups` fails at startup on an `~alone` name it lacks (first push of
this fix: `Failure("run_groups ~alone: no such group: resolver")` in `test (macos-26, all)`). `MARCH_TEST_PROCS=4` run of the
whole suite: 117 groups pass, `resolver` last in 21.6 s.

## Not changed

The 30 s bound and the test's size. The test's comment says the fixed code takes 3-5 s and
the pre-fix scan ~31 s; on Linux it is ~20 s now, so the bound leaves less margin against
a regression than the comment suggests. Worth revisiting separately.
