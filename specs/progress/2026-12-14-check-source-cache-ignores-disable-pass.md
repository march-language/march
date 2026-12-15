`[P3]` # The `--check` source cache does not key on `--disable-pass`

A clean `march --check FILE` stores its result in the source-level CAS; a later
`march --check --disable-pass lazy-lower FILE` (same source, same HOME) is answered from it and
exits silently, without running anything. Seen 2026-12-05 while comparing lazy and eager
lowering under `--check`: the eager run printed no `[timings]` at all.

`Pass_switch.cas_tag ()` is folded into the compile key (`bin/main.ml`, the `cas_flags` list),
but the early `--check` lookup (`early_cas`) does not include it, nor is `--disable-pass` in
`source_cache_bypass`.

Impact: debugging only. A `--disable-pass` run meant to test whether a pass matters under
`--check` (a capability ceiling or contract verdict) silently reports the earlier run's result.
`scripts/lazy-lower-gate.sh --check` avoids it with a fresh HOME per run.

Fix: fold `Pass_switch.cas_tag ()` into the `--check` source key, or bypass the source cache
when any pass is disabled. Add a test: check, then check with `--disable-pass` and `--timings`,
and require the second run's stamps.


## Fixed (2026-12-14)

The `--check` arm of `early_cas` in `bin/main.ml` now adds `Pass_switch.cas_tag ()` to its key
flags, the same tag `codegen_cas_tags` folds into the compile key. Test: "--check keys on
--disable-pass" in `test/test_cas_b7.ml` (group `cas_b7` of `run_compiler`). It runs a plain check,
then `--check --disable-pass lazy-lower --timings`, and requires the second run's `infer` stamp. It
fails on the old compiler.
