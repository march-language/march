# A small program's edit should rebuild in at most 1 s of CPU

**Filed:** 2026-12-14. Target and method: `specs/benchmarks.md`, "Compile time".

`scripts/compile-time-bench.sh --opt default --corpus small --check-target` measures a
body-only edit to `bench/compile_time_probe.march` (51 lines) with the default dev build and
warm caches. On 2026-12-14 the median was **1.5 s of CPU** (target 1.0 s), on a loaded
machine; its quietest run was 1.47 s, so the miss is not load.

Where it goes: the back end is about 0.24 s at `-O0` (since `march --compile` defaults to
`-O0`), lowering and TIR about 0.3 s, and the front end about 0.9 s. A `--timings` run under
load split the front end as type inference 1.1 s, refinement checking 0.6 s, stdlib load
0.5 s (inflated, proportions only).

Next actions:
1. Re-measure on a quiet machine (`uptime` under 5) and record the split.
2. `specs/todos/2026-12-02-refinement-fixed-cost-per-compile.md`: the refinement pass's
   fixed cost on a program with no refinements.
3. Profile `infer` on the probe: what in the stdlib environment it re-does per compile.

Close this when `--check-target` reports MET on a quiet machine. CI cannot gate the time;
`test/test_bench_gate.ml`'s `compile-budget` group pins the default clang level and the
IR size of six small programs instead.
