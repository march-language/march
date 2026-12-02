# Refinement checking costs ~0.7 s per compile even for a 6-line program

**Filed:** 2026-12-02. Step S1 of `specs/plans/precompiled-stdlib-plan.md`; measured in
`specs/plans/incremental-codegen-cas-baseline-4.md` §9.

With z3 4.16.0 on `MARCH_Z3`, `Refine_check.check_module` in the `--compile` path takes
0.65–0.73 s on a hello-world program and ~0.7 s on `examples/topology_app` (warm caches, stdlib
bodies already skipped via `refine_skip_stdlib_bodies`). So it is a fixed cost, not user code:
probably stdlib contract/axiom encoding or solver start-up. Profile it (`perf` with a frame-pointer
OCaml switch, or finer `--timings` stamps inside `Refine_check`), find what the time is spent on,
and fix or file it. A fixed cost of this size matters most to small programs, which a
precompiled stdlib barely helps.
