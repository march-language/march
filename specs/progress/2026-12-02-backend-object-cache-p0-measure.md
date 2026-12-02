# Backend object cache P0: measure emit vs clang at `--opt 0`

**Filed:** 2026-12-02. Step P0 of the backend object cache plan, since retargeted as `specs/plans/precompiled-stdlib-plan.md`.

Before building the per-unit object cache, measure on `examples/topology_app`:

1. `llvm-emit` and `clang` separately at `--opt 0` (baselines only split them at `--opt 2`).
2. `clang` compile vs link time (run the `MARCH_ECHO_CC` command as `clang -c` + link).
3. Post-opt function count and `.ll` bytes, stdlib-pure vs user-touched (plan §3 P2 classifier).
4. Stability: diff the stdlib part of the `.ll` before and after a leaf edit.
5. One `perf` profile of `llvm-emit`.

Write the results to `specs/plans/incremental-codegen-cas-baseline-4.md` and record the P2/P4
go/no-go in the plan's §6.

**Done 2026-12-02.** Results: `specs/plans/incremental-codegen-cas-baseline-4.md`; summary in
`specs/plans/precompiled-stdlib-plan.md` §9. All five items measured; a prototype of P2 (split,
link, run, stability under seven edit kinds, `--opt 2` speed) went further than asked.
