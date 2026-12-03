`[P3]` `test_dispatch` reclaim race: the pin-count vacuity guard flakes on a loaded runner (2026-12-03)

`test/test_dispatch.c`, `test_reclaim_race_threads`, failed in CI on PR #1397 (run 47007956944,
job `test (ubuntu-24.04, rest)`, head 84dd56abd), a PR that touches no runtime code:

```
PASS: test_reclaim_race_threads (publishes=1000000 pins=643 blocked_publishes=20575 holder_handshakes=1 overlap=0)
  FAIL [test_reclaim_race_threads:536]: readers actually pinned reclaim candidates (else vacuous)
```

The safety check (`bad == 0`: no reader held a pin across its version's dlclose) passed, and so
did the other guard (`blocked > 0`). Only the vacuity guard `pins >= RECL_MIN_PINS` (10,000)
failed. The publisher hit `RECL_MAX_PUBS` (1,000,000) before the four reader threads had pinned
10,000 candidates, presumably because the readers were starved of CPU on a shared runner. The
guard only checks `sysconf(_SC_NPROCESSORS_ONLN) >= 2`, which says nothing about how much CPU
the readers actually get.

Fix so the guard stays meaningful but does not depend on scheduling luck. For example, stop
publishing on a pin target (or the deadline) rather than on a publish count, so a slow reader
extends the run instead of failing it, and fail only if the deadline passes with fewer pins.
Keep it red on the property it guards: the comment at `RECL_MIN_PINS` says making readers skip
the pin must still trip it.

Done when the guard is driven by pins or time, not publish count; a forced-starvation run (for
example readers pinned to one CPU with the publisher, or `nice`d readers) passes; and the
skip-the-pin perturbation still fails it.
