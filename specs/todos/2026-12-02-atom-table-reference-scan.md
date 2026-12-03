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
