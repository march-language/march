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

## Already fixed (checked 2026-12-20)

Cause: the CPU-time bound of "large multi-file MARCH_LIB_PATH check is not quadratic"
under contention, fixed the next day by 8ef4c2cfa / 5498f3755
(`specs/progress/2026-12-17-resolver-cpu-test-runs-alone.md`): the `resolver` group now
runs alone, after every other group.

How it was checked:

- The job log of run 49853039077 / job 153642176077 (still downloadable) shows the run
  as the todo describes: `march-compiler: 117 groups in 4 processes, ... 1217.1s wall`,
  `resolver (exit 1)`, the group's own output cut by dune. The evidence artifact
  (`test.log`) could not be fetched from here (its storage host is not reachable), so
  the failing case is still not named by this run's own log.
- Two sightings the next day (#1547, release train #1555) did name it: that case at
  31.01 s and 30.20 s of CPU against its 30 s bound, in the same 4-process layout. This
  run was 1.5x slower than main's that day, so it had at least as much contention.
- Every other case in the group is deterministic: the five "file cache" cases key the
  resolver's cache on content digests (`lib/resolver/resolver.ml`, `Digest.string` of
  the file and its span sidecar), not on mtimes, so a rewrite within one second is still
  seen; the rest are single resolve/typecheck calls in their own temp dirs.

The bound itself was left as it is (see the 12-17 file's "Not changed").
