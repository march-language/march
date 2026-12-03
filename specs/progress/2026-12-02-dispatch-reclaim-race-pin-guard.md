`test_dispatch` reclaim race: the pin-count vacuity guard no longer flakes on a loaded runner (2026-12-02)

Closes `specs/todos/2026-12-03-flaky-dispatch-reclaim-race-pin-guard.md` (filed on PR #1397's
branch; delete that file if it reaches main after this entry does).

`test/test_dispatch.c`, `test_reclaim_race_threads`, failed on CI (`test (ubuntu-24.04, rest)`,
PR #1397) with `publishes=1000000 pins=643`: the publisher ran into its fixed 1M publish cap in
about 2 s while the four reader threads were starved, so the `pins >= RECL_MIN_PINS` guard failed
although the safety check passed.

The publisher is now bounded only by `RECL_DEADLINE_S`. It stops once the race is shown
(`RECL_MIN_PUBS` publishes, at least one blocked publish, `RECL_MIN_PINS` pins). Once the publish
targets are met, it sleeps 200 us every 64 attempts so starved readers get the CPU, and the guard
fails only if the deadline passes first (the result line then says `deadline_hit`). With no
publish cap, the closed flags are a 64K ring indexed by `k`, each cleared before its next occupant
is published. At most `MARCH_MAX_LIVE_VERSIONS` versions are pinnable at once, so a reader never
sees a recycled flag. `recl_fn`/`recl_handle` compute in `uintptr_t` so a large `k` cannot wrap.

Verified on a 14-CPU macOS box at load ~40:
- Forced starvation (`usleep(1000)` per reader iteration): the old code fails with
  `publishes=1000000 pins=1952`; the new code passes with `publishes=517022 pins=10002`.
- Readers skipping the pin still trip the guard: `pins=2 ... deadline_hit`, FAIL.
- 20 runs in a row of `_build/default/test/test_dispatch_runner` pass.
