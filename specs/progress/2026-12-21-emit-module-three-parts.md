# `emit_module` split into prepass, unit and shared parts (2026-12-21)

Step S2's first PR in `specs/plans/precompiled-stdlib-plan.md` ("Emitter
units"), package B1 of the compiler-speed plan. A pure refactor: the emitted
LLVM IR is byte-identical for every program.

## What changed

`Llvm_toplevel.emit_module` was one 900-line function that emitted a whole
program as one string, with a finaliser that read accumulators on the emitter
context. It is now three functions in three files, composed over exactly one
unit by `Llvm_emit.emit_module` (same signature as before, still the public
entry point):

| | |
|---|---|
| `Llvm_prepass.prepass` | Resets the per-program process state and computes the whole-program facts: hot-reload name table, kind table, constructor info, extern map, top-level function signatures, mutual-TCO groups, native-vector parameters. Emits nothing. Returns `Llvm_prepass.t` (a `private` record). |
| `Llvm_unit.emit_unit` | Emits a list of functions (and the mutual-TCO groups they belong to) through `Llvm_ctx.unit_ctx p_facts` and returns a `unit_ir`. |
| `Llvm_shared.emit_shared` | From the prepass and the `unit_ir` list: target preamble, extern declares, hot-reload setup, the entry point (`main`, test runner, patch `__march_init`, WASM island exports), registrations, the atom table, capability markers, the function table. |

`Llvm_ctx.unit_ctx facts` is the seam. It returns a context that shares the
fact tables with the prepass context and has fresh accumulators: `buf`,
`preamble`, `extra_fns`, the three counters, `call_tag_globals`,
`emitted_wraps`, `static_clos`, `emitted_eq_fns`, `emitted_dispatch_fns`,
`unknown_decls`, `hr_so_slots`, `rec_shape_globals`, the four `ctor_desc_*`
fields, `atom_names`, `atom_table_defined`, and the per-function scratch
tables. It refuses a prepass context that has emitted code.

`unit_ir` carries everything the finaliser used to read from the context:

| field | was |
|---|---|
| `u_preamble` | `ctx.preamble` (minus the unboxed-aggregate type lines, now `p_type_decls`) |
| `u_body` | `ctx.buf` |
| `u_extra_fns` | `ctx.extra_fns` |
| `u_ctor_desc` | `Llvm_ctor_desc.flush ctx out` |
| `u_atom_names` | `ctx.atom_names` |
| `u_atom_table_scan` | `emit_atom_show_table`'s text search of `ctx.buf` and `ctx.extra_fns` |
| `u_rec_drops` | `Llvm_data.shape_drop_registrations ctx` |
| `u_hr_so_slots` | `ctx.hr_so_slots` |
| `u_called_c_symbols` | `Llvm_builtins.called_c_symbols ()` |

Three things moved to make that possible:

- The hot-reload setup wrote its `@.hr_hash<N>` / `@.hr_sighash<N>` /
  `@.hr_name<N>` / `@.hr_sock_env` constants and the patch epoch cell into
  `ctx.preamble` before the first body. They are now a buffer of
  `emit_shared`'s, placed where they were: after the type lines, before the
  unit's own globals.
- `emit_atom_show_table` is split into `atom_table_scans` (the gate's mode),
  `atom_table_scan_hit` (the text search) and `atom_table_ir` (pure: names in,
  IR out). The REPL/JIT entry point keeps its signature and behaviour;
  `emit_shared` builds the table from the units' atom names.
- `fn_table_wanted` was a module-level ref and is a local of `emit_shared`.

## Not moved, and why

`emit_shared` still reads these from process state or by scanning text:

- **The function table** (`fn_table_block`) scans the assembled module text
  for `define` lines. A per-unit table needs the runtime's registration to
  take more than one table (package B0); until then one scan over the one
  module is the only byte-identical form.
- **`--debug-info`**: the metadata ids are a program-wide counter filled by
  `emit_fn` (`dbg_next_id`, `dbg_nodes`, `dbg_subprograms`, `dbg_prov_nodes`),
  and `attach_call_dbg` is a text pass over the finished module. Moving the
  counter is a numbering change (B2b).
- **`Llvm_builtins.called_syms`** stays a process-wide table: `mangle_extern`
  has no context argument, `emit_shared` resolves symbols of its own, and
  `bin/main.ml` reads the set after emission. `unit_ir` carries a snapshot;
  `emit_shared` unions the snapshots with the live table.
- **The representation audit** (`Llvm_ctx._repr_audit`), read by
  `repr_audit_report` and check 4 of `--verify-tir`. It is a diagnostic side
  channel and does not reach the output.
- **`closure_drop_wants`** walks the whole TIR module to build
  `march_clo_drops_register`. One registration per unit is B3's.
- **`emit_extern_declares`** scans the target preamble's text for the symbols
  it already declares. That text belongs to the shared part, not to a unit.

Left alone on purpose: every counter and name (`ctr`, `blk`, `str_ctr`,
`@.str<N>`), one unit only, no `linkonce_odr`.

## How it was checked

- `scripts/oracle-base.sh ir`: **IR IDENTICAL across 644 programs** after each
  of the two commits. Proven red first: a second space in `main`'s
  `call void @march_run_scheduler()` changed 643 of the 644 manifests.
- The IR oracle only runs plain `--emit-llvm`. The finaliser paths it never
  reaches were compared against a build of the merge-base, on 26 programs under
  each of `--debug-info`, `--hot-reload <Mod>`, `--hot-reload <Mod>
  --compile-so`, `--compile-so`, `--test`, the three WASM targets, `--rc-trace`,
  `--verify-tir` and `--pin-main`: every `.ll` identical (the `--debug-info`
  ones after normalising the working directory in `!DIFile`). That comparison
  also went red on the same perturbation.
- `scripts/determinism-oracle.sh --corpus small` and the full
  `scripts/run-tests.sh`, including `test_jit`.

Code motion and the refactor are separate commits: the first splits the
function in place, the second moves the three parts into their own files.
