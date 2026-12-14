# An idle runtime dozes instead of waking every millisecond

**Done 2026-12-14** (PR #1515). An idle scheduler waited 1 ms on `g_idle_cv` forever, and
the preemption daemon slept 1 ms per tick forever. So an idle process woke about 1,000
times a second per thread.

**Change** (`runtime/march_scheduler.c`, "Dozing" and "Preemption-daemon doze"):

- A scheduler that has had 50 empty waits in a row, while no scheduler is running a proc,
  waits up to 250 ms. Every push to a shared run queue, a shutdown request and the end of the
  run wake it (`idle_wake`). A scheduler that starts running a proc wakes the dozers
  (`sched_kick_dozers`), so they can steal again.
- After 50 ticks in a row with no scheduler busy, the daemon dozes until the earliest timer
  deadline, at most 250 ms. A dispatch, a timer pushed ahead of its wake time, and
  `march_sched_preempt_stop` kick it awake.
- `march_sched_idle_ns` adds in the wait in progress (`idle_since`, under a seqlock), since
  one wait can now last 250 ms.

**macOS: the doze waits on a `NOTE_CRITICAL` kqueue timer.** The first version dozed on a
condition variable on every platform. On the `macos-26` CI runner, under the full test
load, timers then fired about 100 ms late: `test_scheduler_idle` measured a 1 s park 92 ms
late and a 20 ms park 104 ms late. `adversarial-regressions` #48, a hot-reload test, also
failed. Its feeder task loops `sleep_ms(20)` 150 times and should finish within the test's
window. It was still running at the check, holding 6 pins on the old epoch (the test expects
1), and only 84 old messages had been converted (113 on Linux). XNU coalesces an ordinary timed wait
(`pthread_cond_timedwait`, `nanosleep`) by a slack that grows with the wait's length and
with how throttled the process is, up to 100 ms. A 1 ms tick barely felt it, but a doze to a
timer's deadline did. A `NOTE_CRITICAL` `EVFILT_TIMER` is not coalesced. A kick also
triggers an `EVFILT_USER` event on the same kqueue, which stays set until it is read, so a
kick that lands between the flag check and the wait still ends the wait. Linux keeps the
condition variable: its default timer slack is 50 us.

**Tests.** `test/test_scheduler_idle.c` covers a timed park after everything has dozed off,
a shorter timer armed during a doze, stealing from a proc that spawns after a doze, and a
prompt exit. Neither the lateness nor the #48 failure reproduces on Linux, even with the
test pinned to 2 CPUs under 8 busy loops. The kqueue path was checked against libkqueue
(20 ms timer dozes end at 20 ms, a kick at 50 ms ends a 250 ms doze at 50 ms). It has not run on
macOS outside CI.
