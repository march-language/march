# `march check APP LIB` reports an import of LIB's module as unresolved

Logged and fixed 2026-12-17.

Since `march check` started reporting the resolver's errors (commit 1d33ddf1,
`2026-11-23-resolver-errors-ignored-check-cmd-lsp.md`), checking an app together with a
library file it imports failed:

```
march check ci/logger_app.march lib/observability/logger.march
ci/logger_app.march:8:2: error: Module `Bastion.Logger` not found (looked for `bastion/logger.march` in the source directory). [import_unresolved]
```

`run_check_cmd` (`bin/main.ml`) calls `resolve_imports` once per listed file, and each
call looks only at that file's search path. `logger_app.march`'s walk cannot find
`Bastion.Logger`, but `logger.march` is listed and declares it, so the module is in the
check. Before 1d33ddf1 the error was dropped and this worked; bastion's CI relied on it.

Fix: `run_check_cmd` drops a resolver "Module `M` not found" error when `M` is declared by
one of the listed files (`file_modules`). `Resolver.unresolved_module` names the module of
that one kind of error; a circular import, an unreadable file and `dep_module_conflict`
still stand.

Test: `test/test_dep_grants.ml`, "march check: a module from another listed file": the app
and the library file together pass; the app alone still fails with the import error. The
library file lives outside the app's directory, since the resolver scans the source
directory for a file declaring the module.
