# Typechecker: false `overlapping_impl` for the entry module's own type (2026-12-17)

From `specs/todos/2026-09-18-cluster-node-service-follow-ups.md` (the `swim_driver` bullet,
found 2026-12-16; see `specs/progress/2026-12-16-stdlib-modules-check-clean.md`).

`march --check stdlib/swim_driver.march` reported

    Overlapping implementation: `impl Eq(Event)` conflicts with a generated implementation

and so did `json_stream.march`. Both modules declare `type Event` with `derive Eq`. Two
types with one short name in different modules may each implement an interface;
`register_impl_shape` (`lib/typecheck/typecheck.ml`) allows the pair when it knows both
declaring modules (`modules_distinct`). It finds the module of a bare head `T` by looking
up `decl_module ^ ".T"` in `env.types`. For a top-level impl of the ENTRY module that key
does not exist yet: pass 1 binds the entry's types under their bare names, and the
qualified binding is made in pass 1b, after the impls are registered. So the head had no
module (`old=JsonStream new=NONE` in a debug print) and the pair counted as overlapping.

Fix: `check_module_core` collects the type names the entry module declares at its top level
and passes them to `register_impl_shape` (`?own_types`) at the one call site that registers
the entry's own impls. A bare head naming one of them belongs to the entry module.
Nothing else changes: a second impl for the same type in the same module is still
`overlapping_impl` (checked), and impls on imported types still have no module.

Who saw it: a stdlib module checked as the entry. A user program whose entry module has
its own `type Event` + `derive Eq` beside `JsonStream`, or beside a library module with
its own `Event`, was accepted before the fix and still is (interpreted and compiled, same
output), so there is no CHANGELOG entry.

Also: `stdlib/json_stream.march`, `num_start`'s unused parameter `c` is now `_c` (the one
other diagnostic the module had).

Tests: `test/dune` pins `swim_driver_check.out` and `json_stream_check.out` empty, like
`cluster_node`. Both rules fail without the typechecker change.
