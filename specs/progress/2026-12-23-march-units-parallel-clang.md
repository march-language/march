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

## Measured on forgepm

forgepm `8b3ca15`, this branch, 4-core Linux (x86-64, clang 18, z3 4.8), dev
build (`--opt default`), `scripts/compile-time-bench.sh --corpus forgepm
--runs 1 --scenarios cold,edit_body`, three rounds, the three settings
interleaved within each round. Medians of 3, seconds. `forge build` compiles
under `--hot-reload` and runs `march check` beside the compile; `forge test`
does neither. "clang" is the unit compiles; with one unit it is the single
compile-and-link command, so the link is not separate there.

| scenario | driver | `MARCH_UNITS` | forge wall | llvm-emit | clang | link | back end | compiler CPU |
|---|---|---|---|---|---|---|---|---|
| edit_body | forge build | unset | 57.3 | 8.0 | 13.2 | (in clang) | 21.3 | 56.7 |
| edit_body | forge build | 4 | 47.3 | 7.8 | 4.3 | 0.59 | 13.0 | 54.8 |
| edit_body | forge build | 8 | 43.4 | 8.1 | 3.5 | 0.65 | 12.3 | 52.5 |
| edit_body | forge test | unset | 60.0 | 6.4 | 16.0 | (in clang) | 22.4 | 59.4 |
| edit_body | forge test | 4 | 47.5 | 6.1 | 4.8 | 0.20 | 11.1 | 59.9 |
| edit_body | forge test | 8 | 47.3 | 8.1 | 4.1 | 0.22 | 13.0 | 58.1 |
| cold | forge build | unset | 80.9 | 6.6 | 35.6 | (in clang) | 42.1 | 80.2 |
| cold | forge build | 4 | 71.0 | 7.1 | 24.4 | 0.60 | 32.2 | 78.5 |
| cold | forge build | 8 | 76.9 | 8.9 | 22.4 | 0.60 | 31.5 | 83.5 |
| cold | forge test | unset | 99.2 | 6.7 | 41.6 | (in clang) | 48.3 | 98.2 |
| cold | forge test | 4 | 80.1 | 6.1 | 28.7 | 0.18 | 35.2 | 90.7 |
| cold | forge test | 8 | 78.1 | 8.1 | 27.7 | 0.20 | 36.0 | 88.0 |

- After a body edit the clang step goes from 13.2 s to 4.3 s (4 units) or
  3.5 s (8 units) under `forge build`, and from 16.0 s to 4.8 s or 4.1 s under
  `forge test`: about a third of its serial time on four cores.
- The whole `forge build` after a body edit is 10 s shorter with 4 units and
  14 s shorter with 8 (57.3 to 47.3 and 43.4 s).
- Cold, the clang step still holds the C runtime's own compile (serial, about
  20 s here), which the split does not touch.
- The link is 0.6 s under `--hot-reload` (the default linker: the driver does
  not use `lld` for a hot-reload server) and 0.2 s with `lld`.
- `llvm-emit` does not get cheaper: it is one thread writing every unit. With
  8 units it is about 1 s slower in some runs (each unit repeats the preamble
  and is scanned once for cross-unit declares).
- Compiler RSS is unchanged (1.27 to 1.35 GB in every row; the bench reads the
  `march` process, not its clang children).
- The machine drifts: the same row's whole compile moved by up to 25% between
  rounds (47.6 to 60.0 s for the one-unit body edit). The clang step's ranges
  do not overlap (13.1 to 16.6 s with one unit, 3.0 to 4.6 s split, body
  edit, `forge build`). 4 units against 8 is inside the noise.

## Could `llvm-emit` be split per unit too

Not implemented. Emission is sequential OCaml that fills process-wide state,
so the units cannot simply run on OCaml domains:

- `Llvm_builtins.called_syms` (every C symbol resolved, read back for the
  capability markers and by the driver), `Llvm_ctx._repr_audit` (read by
  `--verify-tir` check 4), the `--debug-info` counters in `Llvm_toplevel`,
  `Unwind`'s pad table and the `Hashtbl`s of the prepass facts are all plain
  mutable globals or shared tables.
- A unit's emitter context is already its own (`Llvm_ctx.unit_ctx`): text
  buffers, name counters, helper sets. That part is ready.

The cheaper route is `fork` after the prepass, one child per unit: each child
emits its unit, appends its cross-unit declares, runs `finish_ir`, writes its
`.ll` and can start its own `clang -c`, then sends the parent the small
summary `emit_shared` needs (`u_called_c_symbols`, `u_atom_names`,
`u_atom_table_scan`, and the unit's `define` signatures for the shell identity
table). The parent emits the shared unit last. What it takes:

1. `unit_ir` split into text (stays in the child) and summary (marshalled
   over a pipe); errors raised during emission (`Ambiguous_iface_call`,
   `Tir_verify.Failed`) marshalled back and re-raised in unit order.
2. The first unit's functions emitted in a child as well, or the parent emits
   them while the children run.
3. A fall-back to in-process emission under `--verify-tir` and
   `MARCH_REPR_AUDIT`, whose findings live in the process state above.
4. A memory check: each child is a copy-on-write image of a 1.3 GB heap, and
   the OCaml GC writes to pages it scans.

Expected gain on forgepm: `llvm-emit` from about 7 s to about 2 to 3 s on
four cores, on top of the clang saving above.
