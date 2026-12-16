# Flake: `resolver` group failed once in `test (ubuntu-24.04, compiler)`

PR #1540, run 49853039077 attempt 2, job 153642176077 (2026-12-16): 1 of 117
`march-compiler` groups failed, `resolver (exit 1)`. The PR changes nothing the group
tests (test runners, CI config and docs only).

The failing case is unknown: dune cut the middle out of the suite's output
("TRUNCATED BY DUNE") and the group's output was in the cut. `Test_helpers.run_groups`
now repeats a failed group's output at the end, so the next sighting will name it.

Unconfirmed suspect: "large multi-file MARCH_LIB_PATH check is not quadratic", which
asserts under 30 s of CPU time. The runner was about 1.5x slower than usual (suite wall
1217 s against 794 s on `main` the same day), and since PR #1538 four groups share the
runner's cores. Do not raise the bound without a log that shows that case failing.
