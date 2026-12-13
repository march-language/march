# Vault distinct-keys scaling test times CPU, not the wall clock

**Done 2026-12-13.** `test/test_vault_distinct_keys_scale.c` (`@vault-scale`, run by the
`macos-checks` and `conformance` CI jobs) failed four times in a row on the 3-core macOS
runner for PRs that touched no runtime code. It measured 3.2x-3.5x against a 2.7x bound at
T=3, which is worse than full serialisation, so the cause was the runner's load. A wall
clock cannot tell a reader waiting on a lock from one waiting for a core.

**Change.** Each reader times its own `CLOCK_THREAD_CPUTIME_ID`. The assertion compares
the median CPU time of the FASTEST reader in a 4-thread parallel run against the median solo
CPU time, with a fixed bound of 4.0x. T is always 4 on any box with 2 or more cores. CPU
time does not care that 4 threads share 3 cores, and at T=2 a mutex regression could not be
told from the real lock under either clock. The wall ratio is still printed, but it is not
asserted.

The fastest reader, not the mean: readers pick one of 16 lock stripes by hashing
`pthread_self()`, so about a third of 4-thread runs put two readers on one stripe, and the
mean then reached 2.96x on the real lock. A regression slows every reader; a collision
slows only the readers that share a stripe.

**Evidence** (14-core dev box):

| build | CPU ratio, fastest reader |
|---|---|
| real striped lock, 60 runs | 0.96x-2.42x |
| `-DVAULT_SCALE_SIM_SHARED_WORD` (round 1's single reader word) | 7.5x-9.2x quiet, 5.1x-8.8x under 28 busy loops |
| `-DVAULT_SCALE_SIM_MUTEX` (the original table lock) | 8.3x-9.6x quiet, 8.6x-8.7x under 28 busy loops |

Over the same runs, the old wall ratio of the real lock moved from 1.2x to 3.4x with load
alone; the old test would have failed it. The two `-DVAULT_SCALE_SIM_*` builds stay in the test file so the RED can be
reproduced. The test header's ROUND 6 paragraph has the reasoning.
