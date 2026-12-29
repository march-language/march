`[P2]` `compile-time-bench.sh` never hits the dependency typecheck layer (2026-12-29)

`forge_once` sets `MARCH_BENCH_LOG` to a new path for every step. `Stage_typecheck.env_for_key` puts
every `MARCH_*` variable in the layer's key, so each timed build has a key no other build had. After a
whole forgepm run the store held four `.slot` files and no layer. Real builds are not affected: plain
`forge build`s of the same copy missed once, built the layer on the second edit and hit after that.

Effect: forgepm timings since the layer landed (#1701) leave out its saving, about 1.7 s of CPU in
each of the check and the compile.

**Fix.** Give the harness's variables names that do not start with `MARCH_`, do two untimed edits
before the first timed one, and fail the run if the layer did not hit. This is R0 of
`specs/plans/2026-12-29-resident-compiler-plan.md`.
