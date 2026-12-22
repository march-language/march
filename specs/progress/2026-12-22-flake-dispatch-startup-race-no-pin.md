# Flake: `test_dispatch` "enter() pinned at least some fully-published versions" (2026-12-22)

Seen on CI, PR #1615 (`test (ubuntu-24.04, rest)`, run 50944735852), whose diff does not touch
the dispatch table.

`test_startup_publish_enter_race` stopped its workers right after publishing the last slot. On a
loaded runner no worker had run since the first publish, in any of the 500 cycles, so nothing was
pinned and the coverage check (`ok > 0`) failed. Pinned to one core (`taskset -c 0`), 24 of 25 runs
failed.

Fixed in the test: before stopping, it waits up to 10 s for the first pin. Every slot is live by
then, so a worker that runs must pin one. 0 of 50 runs fail now, 25 of them on one core. With the
workers made to see `enter()` as always `NULL`, the check still fails.
