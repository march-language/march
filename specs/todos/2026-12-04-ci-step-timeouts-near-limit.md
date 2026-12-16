`[P2]` # CI: two jobs fail by hitting their 75-minute step limit, with no failing test

Found by classifying the 55 failed `ci.yml` runs of 24 Nov - 4 Dec 2026 (see
`specs/plans/2026-12-04-ci-time-cuts-plan.md`). Of 27 flaky runs, 12 failed on a step-budget
timeout with every test that finished passing:

| Job | Runs | Example runs |
|---|---|---|
| `test (macos-26, all)`, Test step (75 min) | 7 | 47329651796 (PR), 46796500391, 46493535337, 46470805621, 45711459643 (main) |
| `test (ubuntu-24.04, refinecheck)`, Test step (75 min) | 5 (4 with no other failure) | 47175382035, 47100836440 (PR), 46649921867 (main); all four flake-only runs are 1-4 Dec |

A timeout fails the whole run, and the rerun costs a full run of runner minutes (~500 Linux,
~90 macOS). Both jobs run close to the limit on a normal runner, so a slow runner tips them over.
The macOS one is listed as a known flake in the steward skill; the refinecheck one is not.

Don't raise the limits. Fix by running less, or by making the work cheaper:
- macOS: the macOS cuts in the plan (A, B, C done 2026-12-04; the keep-list part of A is
  `2026-12-04-ci-macos-keep-lists.md`).
- refinecheck: the heavy-groups-first order (`2026-12-04-ci-refinecheck-heavy-groups-first.md`)
  shortened the tail; the remaining cost is per-compile refinement work
  (`2026-12-04-refine-check-fixed-cost-per-compile.md`).

Done when neither job has timed out on main for two weeks, judged from the job's step durations,
not from one green run.

## 2026-12-16 sighting

`test (ubuntu-24.04, refinecheck)` timed out at 75 minutes on PR #1537 (run on head 6fea121c6,
job 152919209530), with no test failure before it. The PR does not touch `lib/refinecheck/`.
