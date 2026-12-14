# `[P3]` Flake: `test_vault_distinct_keys_scale` failed once on the macOS `macos-checks` job

Filed 2026-12-13 on one sighting, on PR march-language/march#1495 (a branch that does not touch
the vault): run 49071527968, job 150946074963 (`macos-checks`), alias `@vault-scale`.

```
ncores=3 T=3 bound_factor=2.70 solo_median=33ms four_median=99ms ratio=3.00
test_vault_distinct_keys_scale: FAILED — four_median (99ms) not < solo_median (33ms) * 2.70 (T=3, ncores=3)
solo samples (ms): 31 36 33 30 40
parallel samples (ms): 376 99 101 92 84
Assertion failed: (ok), function main, file test_vault_distinct_keys_scale.c, line 209.
```

The same step's `test_vault_write_scale` passed just before it (most-shared lock 6.2%), so
the vault's locks were not shared. That test counts lock acquisitions and is deterministic
(`specs/progress/2026-10-04-vault-write-scale-and-observe-sched-flakes.md`).
`test/test_vault_distinct_keys_scale.c` still asserts a WALL-CLOCK ratio:
`four_median < solo_median * (T * 0.9)`. On a 3-core runner with T = 3 there is no spare
core, so any other load pushes the ratio to 3.0 (one parallel sample here was 376 ms).

The steward skill's flake table says a red `@vault-scale` "is real now"; that is true of
`test_vault_write_scale` only.

**What to do.** Give this test the treatment the 10-04 fix gave its sibling: assert on a
count (the lock probe), keep the timing as printed information; or require `T < ncores`
before asserting on time. Then correct the steward table. Until then: one re-run, and
append the run URL here.

## Second sighting (same day)

PR #1503, commit 085269e, macOS `test (macos-26, all)`: `ncores=3 T=3 ratio=2.71` against
the bound 2.70; `test_vault_write_scale` just before it again counted no shared lock (6.2%).

## Fixed (2026-12-13)

`test/test_vault_distinct_keys_scale.c` now runs `T = ncores - 1` writers (at most 4), so one
core is free for whatever else the machine runs, and skips with a message below two writers
(fewer than 3 cores). The wall-clock assertion stays (`T * 0.9`); a fully serialised vault
still reaches ratio T and fails it. On a loaded 4-core container: `T=3 ratio=2.03`, passed.
The steward skill's flake table now says what each `@vault-scale` test asserts.

## Third sighting, and rounds (2026-12-13)

With a free core the 3-core macOS runner still failed once: `T=2 ratio=1.85` against `1.80`
(PR #1503, commit 3fcda94), while `test_vault_write_scale` just before it counted no shared lock
and printed a ratio of 4.33 at T=3: the runner itself is noisy. The reader stripe is picked by
hashing `pthread_self()`, so which stripes the T threads share is random and there is no
deterministic count to assert, as the write test does. The test now runs up to 3 measurement
rounds and passes on the first whose medians meet the bound; the bound is unchanged. A real
regression (5.6x-9.5x in the test's own history) fails every round. Checked: with the bound
forced to 0.01 it fails all three rounds; unchanged, `T=3 ratio=1.12` passes.

## Superseded (2026-12-13)

`main` fixed the same flake differently and better (PR #1504,
`specs/progress/2026-12-13-vault-distinct-keys-scale-cpu-time.md`): each reader times its own
CPU time, so waiting for a core costs nothing. The spare-core and measurement-rounds changes
above were dropped in favour of it when this branch merged `main`.
