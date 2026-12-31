# `compile-time-bench.sh` hits the dependency typecheck layer (2026-12-29)

R0 of the resident-compiler plan (`2026-12-29-resident-compiler-plan.md`, not on `main` when this
landed).

`forge_once` gave every timed step its own `MARCH_BENCH_LOG`. `Stage_typecheck.env_for_key` puts
every `MARCH_*` variable in the dependency typecheck layer's key, so every timed build had a key no
other build had, and none used the layer. Real builds do, from the third edit on. So every forgepm
number taken since the layer landed left its saving out.

- The harness's own variables are now `CTBENCH_*` (`CTBENCH_EXE`, `CTBENCH_FORGE`,
  `CTBENCH_TARGET_MS` replace the `MARCH_BENCH_*` and `MARCH_COMPILE_TARGET_MS` spellings).
- Each driver gets two untimed body edits before the first timed one: the first makes the layer, the
  second uses it.
- The untimed builds now go through the wrapper's logging path as well. That path adds `--timings`
  to a compile, and the command line is in the key too, so the first version of this fix warmed a
  layer no timed compile asked for. The check below caught that.
- A new TSV column, `layer`, says what became of the layer in each compiler call (`hit`, `built`,
  `off`, `none`). The run exits 1 and names the step when a compile or check after an edit did not
  hit. With `MARCH_TYPECHECK_LAYERS=0` in the environment it does exit 1.

## Baseline

forgepm `0ace563`, March `4d86333f`, 4-core Linux cloud machine, dev `forge build`, 5 runs, every
edit a layer hit in both calls. Rows: `bench/results/2026-12-29-compile-time-x86_64-forgepm-layer-hit.tsv`.

| edit | `forge build` median | range | check | compile |
|---|---|---|---|---|
| edit_body | 23.86 s | 19.64–26.61 | 16.49 s | 23.65 s |
| edit_sig | 20.40 s | 20.12–24.55 | 15.69 s | 20.19 s |
| edit_type | 22.93 s | 22.72–28.11 | 15.60 s | 22.72 s |
| noop | 0.41 s | 0.40–0.42 | - | 0.21 s |

This machine is slower and noisier than the one the plan's 14.0 s was measured on, so compare only
numbers taken side by side on one machine.
