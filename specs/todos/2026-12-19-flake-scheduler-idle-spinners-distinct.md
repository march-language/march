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
