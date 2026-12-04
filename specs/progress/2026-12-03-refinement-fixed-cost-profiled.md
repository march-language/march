# The ~0.4 s refinement fixed cost, profiled

**Landed:** 2026-12-03. Phase 0 item 7 of `specs/plans/incremental-compiler-plan.md`.

`--timings` now stamps `infer`, `refine`, `div-overflow` and `panic-surface` in `bin/main.ml`.
With those stamps and temporary ones inside `Refine_check.check_module_pass`, the refinement
cost of a warm recompile of a hello-world program was split by stage (z3 4.16.0).

- **z3 is not the cost.** A warm recompile sends z3 no queries at all.
- **Two whole-program analyses are:** `Refine_reflect.install` takes 146 ms and
  `Refine_term.analyze` takes 95 ms of the 0.40 s. Both run over every stdlib function, even
  with `skip_stdlib_bodies`.

The cause is not contained, so the item stays open. The table and two candidate fixes are in
`specs/todos/2026-12-02-refinement-fixed-cost-per-compile.md`.
