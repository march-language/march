`[P1]` A local type named like another module's type was substituted into that module's record fields (#1199): fixed 2026-11-30.

**Symptom.** With `type Table` in both `Main` and `Shapes`, a `Shapes.Holder = { table : Table }`
used from `Main` was read as `{ table : Main.Table }`: "expected `{ table : Table }` but got
`{ table : Table }`". Same in a single file with nested modules, across files on
`MARCH_LIB_PATH`, and for generic records (`Box(a) = { inner : Inner, ... }`).

**Cause.** `env.records` stores a record's field types as surface syntax (`Ast.ty`), and
`surface_ty` expands them in the scope of whoever uses the record. A bare sibling reference
(`Table`) therefore resolved to the referrer's own `Table`.

**Fix.** An exported record's field types are qualified with the defining module on the way out
(`Module_registry.qualify_sibling_types`): every bare reference to a type the module declares at
its own level becomes `Mod.Name`. Applied at both export points: a source module's `new_records`
in `lib/typecheck/typecheck.ml`, and `Module_registry.extract_exports` for lazily-loaded modules.
Inside the module itself the bare-keyed records are untouched.

**Still open.** A record whose field mentions its own type still stops unfolding at a bare name
(`specs/todos/2026-11-30-recursive-record-field-loses-its-module.md`), and a nested module's
record still replaces the enclosing module's record of the same name
(`specs/todos/2026-11-30-nested-module-record-replaces-enclosing-record.md`). The issue's "worse
version" (a hang at `--compile`/`--target js` in a larger program) was not reproduced; its
reported trigger was this same capture, and renaming fixed it.

Related: a variant and a record with the same short name in two modules collided too; see
`2026-11-30-variant-hides-same-named-record-in-other-module.md`.

Test: `test/test_compiler.ml` `test_record_field_sibling_not_captured`.
