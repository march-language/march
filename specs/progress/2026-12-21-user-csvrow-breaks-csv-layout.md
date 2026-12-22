# A user type named `CsvRow` breaks compiled `Csv` readers

**Fixed (2026-12-22).** The stdlib type always has the TIR name `Csv.CsvRow` now, and that name
never collides (`Collision_set.declared_layout_types`), so it keeps the niche layout
`march_csv_next_row` builds.

- `Lower_types.bare_tir_name` maps the typechecker's bare `CsvRow` to it, and `lower_ty` does
  the same for a `CsvRow` written in the stdlib or spelled `Csv.CsvRow`. The typechecker's bare
  name is always the stdlib's: a user variant has an identity and a record is unfolded.
- A user variant of that name keeps its identity as its TIR name (`Main.CsvRow`), by the rule a
  user `Option` already had (`Collision_set.shadows_builtin_adt`, now the only copy). It is
  still Boxed and takes collision-range tags.
- `Kind.canonical_name` leaves both spellings alone.

A future stdlib type the runtime builds in a declared layout needs one entry in
`Collision_set.declared_layout_types`.

Found on the way and fixed: with no cached prelude, `march --jit` checks the stdlib between the
program's check and its lowering, which reset the program's type identities, so a user `Option`
or `CsvRow` was lowered as the builtin. `Typecheck_nominal.preserving` puts them back. Filed:
`specs/todos/2026-12-22-jit-eq-duplicate-case-shared-ctor-names.md`.

Tests: `test/native/user_csvrow_beside_csv.march` (variants with the stdlib's constructor names
and with its shape, a record, a generic), `run_stdlib` "Csv readers work beside a user type
CsvRow (compiled)", `test_jit` "a user type keeps its identity on a cold cache under --jit".
The csv builtins do not exist on the JS target.

---

`[P2]` Split out of `specs/progress/2026-12-20-same-short-name-types-unified.md` (the
typechecking and runtime-tag parts shipped; this codegen case did not).

`Csv.CsvRow` has a declared niche layout (`Kind.declared_layout_types`) that the runtime's
`csv_next_row` builds. A user type that is also named `CsvRow` makes the short name
colliding (`lib/tir/collision_set.ml`), which forces the whole group Boxed, so compiled code
matches a Boxed cell against the niche value the runtime built and a compiled `Csv` reader
segfaults. The interpreter is unaffected. Pinning tags (`Collision_set.runtime_built_types`)
does not help: the layout differs, not the tags, so `test/test_ctor_tags.ml` lists `CsvRow`
in `not_tag_pinned`.

The typechecker already keeps the two types apart (a user variant sharing a stdlib short name
gets its own identity in `Typecheck_nominal`); the backends still see the bare name
(`Typecheck_nominal.bare`, `Lower_types.convert_ty`).

Fix direction: give the user type a qualified TIR identity, as `Lower_types.shadows_builtin_adt`
does for a user `Option`, so a bare `CsvRow` in TIR always means the stdlib one and the
stdlib type keeps its declared layout. The same applies to any future stdlib type with a
declared layout that the runtime builds.

Done when a program declaring `type CsvRow = ...` and reading a file with `Csv` compiled
gives the interpreter's output, with a regression test in `run_stdlib` (compiled).
