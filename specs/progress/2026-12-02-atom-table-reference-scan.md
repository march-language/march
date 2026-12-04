# Atom-table reference check scans the whole emitted module (0.2 s per compile)

**Filed:** 2026-12-02. Found by the emission profile in
`specs/plans/incremental-codegen-cas-baseline-4.md` §7.

`emit_atom_show_table` (`lib/tir/llvm_toplevel.ml`, the `in_module` / `referenced` /
`already_defined` checks) decides whether to emit the atom show-table with up to four
`buffer_contains` calls. Each one copies the whole buffer (`Buffer.contents`) and then scans it
byte by byte. On `examples/topology_app` (21.6 MB buffer, no atom calls, so every scan runs to the
end) a scratch probe timed the three `in_module` scans at 0.20 s, about 10% of `llvm-emit`.

Fix: record the facts during emission instead of searching the text afterwards: set a ctx flag
where the emitter writes a call to `@march_atom_to_string`, `@march_logger_dispatch(` or
`@march_logger_get_context(`, and where it defines the table. This also removes one of the
"reads the finished module text" steps the backend object cache plan (P1) needs to remove.
Check: `scripts/ir-oracle.sh` zero diff; `--timings` on topology shows `llvm-emit` ~0.2 s lower.

## Fixed (2026-12-03)

Phase 0, item 4 of `specs/plans/incremental-compiler-plan.md`.

`emit_atom_show_table` no longer searches the AOT module's text:
- **Referenced:** a builtin call reaches the IR through
  `Llvm_builtins.mangle_extern`, which records the C symbol it resolves
  (`called_syms`, the table the capability markers already read);
  `emit_module` resets it before emitting, so after the bodies it says exactly
  which runtime symbols the module calls. The table is emitted when that set
  holds `march_atom_to_string`, `march_logger_dispatch` or
  `march_logger_get_context` (new `Llvm_builtins.called_c_symbol`).
- **Already defined:** a new ctx flag, `atom_table_defined`, set by
  `emit_atom_show_table` itself, the only definer.
- **Kept on the text search:** JIT/REPL emitters (`~jit:true`; they never
  reset `called_syms`, and each module is one small fragment), and a module
  with a user `extern` bound to one of those C symbols (its calls go through
  `extern_map`, not `mangle_extern`).

`march_logger_dispatch` is deliberately not in the set. The old needle for it
was `call ptr @march_logger_dispatch(`, but `logger_dispatch` returns `()` and is
emitted as `call void @...`, so that needle never matched. A first version
counted the symbol anyway, and `scripts/ir-oracle.sh` went red on exactly one
program, `test/native/same_named_builtin_abi_parity` (it calls the dispatcher
without `logger_get_context`), which gained the table. Without it, the oracle
shows zero diff over 537 programs, after going red on a deliberate perturbation
(table forced on).
