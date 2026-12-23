# `MARCH_UNITS`: a program emitted as more than one LLVM unit (2026-12-23)

Package B3 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`, on top
of B0 (more than one runtime function table) and B1 (`emit_module` as
`prepass` / `emit_unit` / `emit_shared`). Experimental and off by default.

## The switch

`MARCH_UNITS=1|<n>|module`, read by the driver (`units_request` in
`bin/main.ml`).

| value | effect |
|---|---|
| unset, empty, `1` | one unit. Nothing changes: `scripts/oracle-base.sh ir` is identical across 656 programs. |
| `<n>`, 2 to 4096 | `n` units, balanced by TIR size, cut in `tm_fns` order |
| `module` | one unit per source file (compiler glue with no source file joins the first unit) |
| anything else | `march` exits 2 with a message |

One unit is kept, whatever the switch says (`effective_units`), for a build
with clang `-O2` or higher (the plan's Global constraints), `--debug-info`
(metadata ids are one program-wide sequence), `--rc-trace` (site ids restart
per unit), a `--compile-so` patch (its slot cells and epoch cell are private
to one module) and every non-native target. Those builds emit the IR they
emit with the switch unset.

The CAS key carries `units=<value>` when the switch asks for a split, so a
split build and a default build never share a cached binary.

## What is emitted

`Llvm_emit.emit_module_units` runs the prepass once, partitions `tm_fns`
(`Llvm_units.partition`), emits each part with `Llvm_unit.emit_unit ~multi:true`
and returns one IR text per unit (`Llvm_units.emit`). The driver compiles each
text with `clang -c` under the flags the one-unit command compiles IR with, and
puts the objects where the `.ll` was on the link line, the first unit first.
`--emit-llvm` writes `<file>.ll` and `<file>.u<k>.ll`.

The first text is the **shared unit**: `emit_shared`'s output around the first
part's functions. It holds everything that exists once per program: `main` (or
the test runner and its test-name strings), the hot-reload slot publishes with
their hash and name strings, the RPC stub registrations, the closure and actor
drop-pair table, the atom table, capability markers, the scope manifest and
the shell identity table. Every other text is the target preamble, the
`extern` declares (with their `internal` range-check shims), the unboxed type
lines, and one part's globals, functions and on-demand helpers.

What crosses a unit boundary:

| thing | how |
|---|---|
| a top-level function | defined once, external linkage as before; a unit that mentions it gets a `declare` built from the definition's own header code and the real kind table (`Llvm_units.fn_declare`). Found by one scan of the unit's text for `@name` (`scan_symbols`). |
| `$clo_wrap`, `__march_eq_*`, `__march_ifdispatch$*` | `linkonce_odr` in each unit that asks for one (`Llvm_ctx.multi_unit`, `session_helper_linkage`, `odr_wrap`) |
| a mutual-TCO group | emitted whole in the unit of its first member |
| `@march_atom_to_string` | one definition in the shared unit, built from every unit's atoms, `hidden` instead of `internal`; other units declare it |
| function tables | one per unit. Unit `k > 0` has `@march_fn_table.<k>`, its length and a hidden `@march_text_end.<k>` |
| record deep drops | per unit: the triples point at globals private to the unit |
| unit start-up | unit `k > 0` defines `hidden @march_unit_init.<k>()`, which registers its record drops and its function table; `main` calls each one right after `march_clo_drops_register()` |
| capability markers | shared unit only, from the union of the C symbols all units resolved |

`linkonce_odr` helpers are left out of the function tables and placed after
each unit's end marker, because the linker may keep another unit's copy, whose
address is outside this unit's bounds. A frame in one resolves to nothing, as
a frame in runtime code does. (`$clo_wrap` was already left out: it is
`alwaysinline`.)

## Hot reload

A `--hot-reload` server build splits. Its slot table, `hr_slot_hashes`, the
per-slot impl and ABI hashes and the name table are computed from the TIR
before emission and published from the shared unit's `main`; the functions
they point at are reached through ordinary cross-unit declares. Slot ids in
call sites come from the prepass name table, which every unit shares. The
manifest and schema globals and the shell identity table are appended to the
shared unit; the identity table reads the signatures of all units.

A `--compile-so` patch stays one unit and loads into a split server as it does
into a one-unit one: the symbols the split adds to the server
(`march_unit_init.<k>`, `march_text_end.<k>`, `march_atom_to_string`) are
hidden, so the server's dynamic symbol table gains only the `linkonce_odr`
helpers, which were exported under the same names before.

## Tests

- `test/test_units.ml` (suite `compiler`, group `units`, 14 cases): placement
  with `module` (caller and callee asserted to be in different units, declare
  matches define, tables and `main` only in the first unit, `main` calls every
  init); deterministic partition; unset and `1` emit the same IR; the four
  fall-backs emit the unset IR; a bad value is refused; same stdout and status
  under `2`, `3` and `module` for a program with cross-unit atoms, structural
  equality, closures and erased-record drops; the panic report (frames from
  both files) byte for byte; the test runner; capability markers equal to the
  one-unit build's; hot-reload slot publishes and names; and a unit whose
  `clang` fails (a fake `clang` on `PATH`): exit 1, clang's diagnostic shown,
  the unit named, no binary, no temporary file left.
- `scripts/units-oracle.sh`: every `bench/*.march` and `test/native/*.march`
  built with one unit and with each requested setting, exit status and stdout
  compared.
- Both were proven red first. With the units' init calls removed from `main`
  on purpose, the oracle stayed green (stdout of that corpus never observes a
  missing registration), so the test program gained an erased-record leak
  probe in each file and a non-inlinable frame in each file; with those the
  perturbed compiler printed `entry record growth 400` and lost two frames.
  That perturbation also found a real bug: the program `main`'s registration
  call is emitted without leading spaces, so the first version of the init
  injection matched only the test runner's `main`. A missed match is now a
  compiler error.
- `scripts/oracle-base.sh ir`: identical across 656 programs with the switch
  unset; red (654 of the 656 manifests changed) with a second space in `main`'s
  `call void @march_run_scheduler()`.

## Known limits

- The partition is by function count and size or by source file, not by
  provenance, and unit texts are not stable across edits (string and SSA
  numbering is per unit, B2b). B4 and B5 need both.
- `--debug-info`, `--rc-trace`, patches and `-O2` builds stay one unit.
- A build with the switch unset leaves a `<file>.u<k>.ll` from an earlier
  split build in place.
