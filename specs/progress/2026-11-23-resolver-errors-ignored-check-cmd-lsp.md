# `march check` and the LSP drop the resolver's errors (dep_module_conflict passes silently)

Logged 2026-11-23 by ocap phase 6, Task 2.

`Resolver.resolve_imports` returns its errors (an unresolved import, and under dependency
grants `dep_module_conflict`). The batch driver reports them (`bin/main.ml`,
`has_resolve_errors`), and since Task 2 `--check-json` prints them too. Two other callers
discard them:

- `run_check_cmd` (`march check FILE...`), `bin/main.ml` around line 7597:
  `let (_resolve_errors, extra_decls, user_files) = resolve_imports ...`;
- the LSP, `lsp/lib/analysis.ml` around line 2579:
  `let (_resolve_errors, extra_decls, _user_files) = ...`.

So under a grants file a module defined twice (app vs dep, dep vs dep, dep vs stdlib), or a
granted root nested in the project, is an error from `march --check` and from a build, but
`march check` and the editor show nothing, and the first module silently wins.

What to do: render the errors in both paths (`Resolver.diagnostic_of_error` gives the code and
notes), make them fatal in `march check`, and publish them as diagnostics in the LSP. Pin each
with a `dep_module_conflict` case.

## Fixed (2026-12-13)

- `march check` (`run_check_cmd`, `bin/main.ml`) collects every checked file's resolver errors,
  reports each once (every file's `resolve_imports` walks the whole search path, so a
  conflict is found once per file) and exits 1. A resolver error counts whichever file its
  span names. Test: `dep_grant_check` "march check reports dep_module_conflict"
  (`test/test_dep_grants.ml`; it passed `march check` before).
- The LSP (`lsp/lib/analysis.ml`) publishes them. One whose span is in another file (a
  dependency's copy of a module) is anchored on the open file's module name, with
  `at FILE:LINE:COL` as a note, or the user-file filter would hide it.
- The LSP server never loaded a grants file, so no grant was active in the editor and a
  `dep_module_conflict` could not arise there. `lsp/bin/main.ml` now loads the file
  `MARCH_DEP_GRANTS` names at startup, as the compiler driver does; an invalid file is logged
  and ignored. Tests: `resolver errors` group in `lsp/test/test_lsp.ml` (an unresolved
  import; a conflict under an active grants file). Both failed before.

Not done: an editor normally starts `march-lsp` without `MARCH_DEP_GRANTS`; forge does not
pass the grants it computes for a build to the editor.
