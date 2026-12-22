# A user type named `CsvRow` breaks compiled `Csv` readers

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
