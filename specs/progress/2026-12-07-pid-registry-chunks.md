# The pid registry tracks live procs, not every pid ever spawned (2026-12-07)

## Symptom

forgepm's pooled queries (depot `Pool.checkout` spawns a task per call) grew RSS on a linux/arm64
`--release` build under `wrk`. With the try-call capture leak fixed
(`2026-12-07-try-call-thunk-captures-freed.md`), `live_allocs()` was flat, every proc was
reclaimed (`march_reclaim_retired_count() == march_reclaim_freed_count()`), and RSS still rose in
doubling steps: 26 → 39 → 64 MB at about 0.57M, 1.1M and 2.1M requests.

## Cause

`g_registry` (pid → proc, for `march_sched_find` and the scheduler's walkers) was one flat
`slots[pid]` array. Pids come from `g_next_pid` and are never reused, so `registry_add` doubled the
array whenever the newest pid passed its capacity, and deliberately leaked the old array (an
unlocked reader might still hold it). Live memory was about 16 bytes per proc ever spawned, and
every locked walk (`march_sched_wait_idle`, `wake_idle_daemons`, `march_sched_stop_epoch`) was
O(pids ever spawned).

## Fix

A two-level table: a directory of pointers to 512-slot chunks (4 KB). `registry_add` allocates a
chunk on the first registration in its range. `registry_remove` retires a chunk to
`march_reclaim` once it is empty and its whole pid range has been handed out (the second test
keeps the newest chunk from being freed and reallocated on every serial spawn). A superseded
directory is retired the same way instead of leaked. Every `march_sched_find` caller is inside a
reclaim critical section, so retirement is safe for readers. The MARCH_DEBUG signal-context walker
cannot enter one; that is the same accepted cost it already had for procs. Walkers skip absent
chunks.

What is left grows by one directory pointer per 512 pids spawned (16 KB per million).

`march_sched_registry_bytes()` reports the table's current size, for tests.

## Test

`test/native/pid_registry_bounded.march`: 200,000 short-lived tasks grow the registry by under
64 KB (the flat array grew by at least 1.6 MB), and an actor spawned before them is still
reachable. The C scheduler suites (churn, count, fdwait, mbox, mt, pin, preinit_spawn, timer) pass;
`test_scheduler_mt` is clean under ThreadSanitizer on Linux (`test_scheduler_churn` runs TSan out
of shadow memory at its end, on main as well).

forgepm `/health` (one pooled query) under `wrk`, linux/arm64 `--release`, with both fixes: flat
RSS over 340k requests, against 113–118 B per request before.

## Also fixed: a timer wake hidden from `march_sched_wait_idle`

CI's `cap_conformance` `grant_actor_restricted_for_life` (compiled) failed on this branch: after
killing a supervised child, `run_until_idle()` returned before the supervisor's restart, so the
app read the old child. Measured under 16-way parallel load on macOS: 13 of 1300 runs with this
runtime, 0 of 1300 with main's; disabling chunk retirement did not help (2 of 500), so the cause
was the walkers' longer scan widening an existing window.

`timer_service` pops a WAKE entry under `g_timer_mu` and wakes its proc after unlocking. In
between, the proc is WAITING with no message and no heap entry, and nothing has bumped
`g_sched_activity`, so a `wait_idle` scan in that window reports idle. The supervisor's second
restart is delayed (backoff), so it parks on exactly such a timer. `timer_service` now calls
`sched_note_activity()` after the wake, as `mbox_push_node` does after a push. With that, 0 of
1600 runs failed.
