# `[P3]` Flake: `test_scheduler_idle` spinners land on one thread (2026-12-19)

`test/test_scheduler_idle.c:146`, case 3 ("dozing schedulers steal work a running proc
spawns locally"):

```c
assert(atomic_load(&g_spin_n) == SPINNERS && distinct >= 2);
```

failed on CI for PR #1574 and PR #1573, both on changes that do not touch the scheduler
(stdlib fuzz fixes), and passed on re-run. The rule is `test/dune`
(`test_scheduler_idle_runner`), built from `runtime/march_scheduler.c` alone with 4
schedulers.

The case parks a spawner for 300 ms so every scheduler dozes, then spawns `SPINNERS` (4)
procs that each spin for 150 ms with `march_yield_from_compiled()`, and requires them to run
on at least 2 distinct threads. On a loaded runner the dozing schedulers can fail to wake
and steal within the 150 ms window, so all four run on the spawner's thread. The assert
tests scheduling timing, not correctness.

## Options

- Make the window independent of wall time: each spinner spins until a shared counter shows
  that a second thread has started one (with a generous deadline, e.g. 5 s, before failing).
- Or record which half of the condition failed (`g_spin_n` vs `distinct`) and print the thread
  ids, so the next failure says whether stealing happened late or never.

Policy until fixed: a re-run is acceptable only when the failing line is this one.

## Fixed (2026-12-22)

The race was in the test. Four 150 ms spinners had to be stolen inside that window, so a
woken scheduler that got no CPU for 150 ms failed the case. The spinners now run until one
of them is on a second thread, with a 15 s limit, and the run prints how long the steal took.

Waiting longer alone would have weakened the case: a doze ended by itself after 250 ms, so a
scheduler nobody woke would steal too. `SCHED_DOZE_MAX_NS` can now be set at build time, and
`test/dune` builds this test with a 60 s doze. A steal inside 15 s therefore needs the wake.

Checked by mutation (the case must fail when dozing schedulers do not steal):

| scheduler | result |
|---|---|
| as shipped | passes, first steal after 0 to 9 ms on an idle machine |
| `sched_kick_dozers()` removed from dispatch | fails, "no dozing scheduler woke to steal" |
| both steals from other deques removed | fails, same assert |

Under load on 4 cores: 200 runs (40 at a time, 12 CPU hogs), 0 failures; 600 runs (100 at a
time, 24 hogs), no failure of this case, slowest steal 85 ms; 100 runs pinned to one core
with 10 hogs, 0 failures. The original failure was not reproduced locally: the old test also
passed this case in those runs. With a 200 ms delay added to a dozer's wake the new case
still passes, with the first steal at 200 ms, past the old window.

The 600-run set did fail 8 times on other asserts of the same test (cases 1 and 2: a timed
park less than 100 ms late). That needs about 30 runnable threads per core; it has not been
seen on CI, and those bounds are unchanged.
