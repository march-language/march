# `[P3]` `march check` has no `--timings` (2026-12-21)

`--timings` is an `Arg` flag of the main driver, so it works with `--compile` and with
`--check`. The `march check FILE...` subcommand, which is what `forge build` and
`forge check` run, hands everything after `check` to `run_check_cmd` as file names
(`bin/main.ml`, the `argv.(1) = "check"` branch): `march check --timings a.march` fails
with `march: --timings: No such file or directory`, and `run_check_cmd` has no stamps of
its own.

So `scripts/compile-time-bench.sh --corpus forgepm` can report the check's wall time, CPU
and peak RSS (its logging `march` wrapper measures them from outside) but not where the
check spends them, while the compile running beside it reports every stage. On forgepm the
check was the longer of the two on 2026-12-03 (baseline-4 §17), so the half of `forge build`
with no breakdown may be the half that sets its wall time.

## Fix

Accept `--timings` in the `check` subcommand (peel it like `--library`) and stamp
`run_check_cmd`'s stages: import resolution, stdlib load, typecheck, the lowering, the
contract and capability passes. Then let the bench wrapper add the flag to a check
(`wrapper()` in the script's `forge_helper.py`; one line) and drop this file's mention from
the script header and `specs/benchmarks.md`. `bin/main.ml` is being split by the
compiler-speed plan's D1, so this goes after that lands.
