`[P2]` **The entry-module reference check costs a second per `march check`**

`Typecheck.entry_references` (`lib/typecheck/typecheck_entry.ml`) runs on every check, before anything is
typechecked. On forgepm (116 listed files, 11 of them with a `main`) it is the `layer-order` section of
`MARCH_TC_PROF=1`: about 1.05 s of a 4.0 s typecheck in `march check`, and about 0.5 s in
`march --compile`. Before the check existed that section was close to zero
(`specs/plans/audits/2026-12-29-interface-cutoff.md`). `march check` is the longer half of a
`forge build`, so this is time a user waits for.

Where it goes, from reading the code (not profiled further): `find` runs `program_references` once per
listed file with a `main`, and each run

- asks `refs` (`module_refs_in_decls ~deep:true`) of every module it reaches, dependencies included: the
  answer does not depend on the entry, so it can be computed once per module;
- walks every module in `references_in`, where `from_import` calls `declared` on the imported module for
  each bare name: also the same every time.

Memoising both by module should take most of it away. The result must stay the same: the rows of
`test/errors/entry_module_reference_*` and the tests of that check.
