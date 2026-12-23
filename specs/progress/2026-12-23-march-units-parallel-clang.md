# Parallel `clang -c` over `MARCH_UNITS` units (2026-12-23)

Package B3p of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`.
Experimental: it only runs when `MARCH_UNITS` asks for more than one unit
(`specs/progress/2026-12-23-march-units-split.md`).

The driver compiled the units one after another. It now starts up to
`MARCH_UNITS_JOBS` compiles at once (default: one per CPU,
`Domain.recommended_domain_count`, never more than there are units; `1` is the
serial order) and waits for all of them before linking
(`run_unit_compiles` in `bin/main.ml`).

- Each `clang` writes stdout and stderr to its own log. The logs are printed in
  unit order when every compile has stopped, so the diagnostics read the same
  whatever order the compiles finished in.
- A unit that fails fails the build with exit 1. No further unit is started,
  the running ones finish, and every failed unit is named
  (`march: clang failed (exit N) on unit K of M`). No binary is written and
  nothing is cached; objects, logs and temporary IR are removed on every way
  out.
- The link line is unchanged: the objects in unit order, the shared unit
  first. Scheduling cannot reorder it.

Tests (`test/test_units.ml`): two units made to fail with three jobs (both
named, diagnostics in unit order although the second finishes first) and with
one job (the build stops at the first); a serial and a parallel build of the
same program print the same output.

Timings on forgepm and the determinism check are in the pull request.
