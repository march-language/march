# The socket wake-latency test judges the median round trip

`test/test_scheduler_fdwait.c` case 8 sends 200 round trips between two green threads and required them
all in under 100 ms. On 2026-12-30 a shared macOS runner took 150 ms and `test (macos-26, all)` went red
on `main` (run 52685542290, `bf068385`). The scheduler wakes these waits promptly; the machine was slow.

The case exists to catch waits that only wake on the preempt daemon's 1 ms tick
(`specs/progress/2026-12-08-fdwait-wake-latency.md`). Now it times each round trip and requires a median
under 1.5 ms. Measured on Linux with a copy of the scheduler whose two I/O pollers are turned off:

| | median round trip |
|---|---|
| healthy, idle machine | 5–6 us |
| healthy, 24 busy processes on 4 cores | 5–11 us |
| pollers off, idle or loaded | 2,160–2,300 us |

The new limit fails the copy 10 times out of 10. A run that takes 150 ms in all cannot fail unless half of
its round trips use up that whole time. The fastest tenth was tried first and does not work: some waits
start just before a tick, so it is about 100 us even with the pollers off.
