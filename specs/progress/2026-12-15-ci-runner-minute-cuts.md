# CI: stop spending runner minutes on settled runs and idle cores

The org's free plan caps concurrency (20 Linux, 5 macOS jobs), so the cost of CI is
job-minutes, which turn into queue time for every other PR. Measured over 88 `ci.yml`
runs of 2026-12-14..15 (a job cancelled while queued counted as zero): a green PR run
cost about 530 Linux and 90 macOS job-minutes, its slowest job took 60-70 minutes, and
runs took 3-4 hours wall because jobs waited 1-3 hours for a slot. Of about 34,000
Linux minutes, 46% went to runs that ended green, 29% to runs that ended red (9,100 of
those minutes in jobs that passed after another job had already failed) and 24% to runs
cancelled by a newer push.

What changed (`.github/workflows/ci.yml` unless named):

- **First failure cancels the rest of a pull request's run.** Every job ends with a
  step that runs `gh run cancel` when the job failed (`permissions: actions: write`).
  Not on pushes to `main` or manual runs. A PR labelled `ci-run-all` is exempt.
- **`run_compiler` and `run_codegen` run their alcotest groups in one process per core**
  (`Test_helpers.run_groups`, `MARCH_TEST_PROCS=$(nproc)` in the `compiler` and
  `codegen` shards). Each was one busy core of four for 32 and 22 minutes. Locally, 4
  processes: `march-compiler` 117 groups, 1830 tests, 398 s wall against 1003 s of summed group
  time; `march-codegen` 113
  groups, 881 tests, 354 s wall against 898 s of summed group time. Every group passed
  beside the others on the first run, so no group needed isolating.
- **Draft pull requests run nothing in `ci.yml`.** Root jobs are guarded on `draft`;
  `ready_for_review` is a trigger.
- **Site-chrome changes under `docs/` skip `ci.yml`** (`_layouts/`, `_config.yml`,
  `Gemfile*`, `CNAME`, `pagefind/`, `.png`, `.webp`), as Markdown-only changes do.
  `docs/_includes` and the SVGs are not in the list: `scripts/browser-repl-smoke.js`
  reads `docs/_includes/error-playground.html` and `scripts/check-explainer.sh` the
  explainer include and fallback SVGs.
- **`Set up toolchain` no longer fails on apt** in the two ways seen (7 of 36 failed
  jobs): `.github/actions/apt-mirror-fallback/apt-mirror-fallback.sh` switches off the
  image's vendor apt sources (a 403 from `packages.microsoft.com` failed `apt-get
  update`), sets apt retries and timeouts, and treats a default mirror that takes over
  15 s for a 1.5 MB index as down (one run got ~60 kB/s and hit the 40-minute step
  limit). Checked in an `ubuntu:24.04` container: a broken vendor source is switched
  off and `apt-get update` exits 0; a forced probe timeout moves apt to a fallback
  mirror and a package installs from it.

Not done, on purpose: splitting `reflect-lemma` in `test_refinecheck`. The suite's wall
on CI (3331 s, 4 processes) is well past its longest group (`reflect-lemma`, 1790 s, a
group that starts first), so the job is bound by total CPU, not by one group's tail; a
split would move nothing. PR #1536 cut the reflection groups' CPU itself. `run_errors`
already fans its compiler runs out 8 at a time (`MARCH_JOBS`), so it was left alone.

Not yet measured on CI runners: the `compiler` and `codegen` shard times after this
change, and how often a flaky job now takes a whole PR run down with it.
