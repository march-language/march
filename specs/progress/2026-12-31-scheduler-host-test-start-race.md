# test_scheduler_host assumed the scheduler was up after 50 ms

`test_scheduler_host` failed once in CI (`test (ubuntu-24.04, rest)`, run
52977490670) with `Assertion \`atomic_load(&g_sock_done) == 0' failed`.

The test starts the scheduler on a thread, slept 50 ms, and then expects a
hosted proc to park on a socket. `march_sched_wait_fd` parks only once the
preemption daemon runs. Before that it blocks the thread until its deadline,
so on a loaded runner the wait was already over when the test looked.

The test now waits until the daemon runs. Delaying the scheduler thread by
300 ms gives the CI failure every time before the change, and passes after it.
The runtime is unchanged.
