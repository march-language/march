`[P3]` `Llvm_shared.emit_shared` still reads six things that are not in `unit_ir` (2026-12-21)

The `emit_module` split (`specs/progress/2026-12-21-emit-module-three-parts.md`)
moved every accumulator it could without changing a byte. These stayed, and
each blocks emitting more than one unit:

1. The function table scans the assembled module text for `define` lines
   (`Llvm_toplevel.fn_table_block`). Per-unit tables need
   `march_fn_table_register` to accept more than one.
2. `--debug-info` metadata ids come from a program-wide counter in
   `lib/tir/llvm_toplevel.ml` (`dbg_next_id` and its tables), and
   `attach_call_dbg` rewrites the finished text.
3. `Llvm_builtins.called_syms` is process-wide. Done for split builds
   (2026-12-26, `specs/progress/2026-12-26-emit-skip.md`): with `multi`,
   `Llvm_unit.emit_unit` empties the set, emits, takes the unit's own symbols
   as `u_called_c_symbols`, and merges the earlier ones back. A one-unit build
   still takes the snapshot, so its text is what it was.
4. `Llvm_ctx._repr_audit` is process-wide (diagnostics and `--verify-tir`
   check 4 only).
5. `closure_drop_wants` walks the whole TIR module for
   `march_clo_drops_register`.
6. Hot-patch slot cells (`u_hr_so_slots`) and record-shape drop triples
   (`u_rec_drops`) name unit-private globals; `emit_shared` references them
   from the entry point, which only works while the unit and the shared part
   are one LLVM module.

Also: with more than one unit, `emit_shared` concatenates the units' text
into one module. It must instead return the shared part's own text.
