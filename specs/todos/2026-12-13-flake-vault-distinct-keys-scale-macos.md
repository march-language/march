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
