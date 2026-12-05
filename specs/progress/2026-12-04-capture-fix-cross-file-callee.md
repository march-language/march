# `capture_into_pure`: the fix edits a callee in another file

A capturing closure passed to a bare callback parameter of a function in another file of
the same project (forgepm's `Forgepm.Repo.transaction(f : DbConn -> Result(a, String))`,
called from controllers) got `capture_into_pure` with no fix: only a note naming the
`needs c` header to write. `forge fix` said "no auto-fixable diagnostics found". The fix
was suppressed on purpose (`lib/typecheck/capture.ml`, `at.file = b_at.file`) because a
fix edit carried no file of its own, so every consumer applied it to the diagnostic's file.

## What changed

- **Compiler (`lib/typecheck/capture.ml`).** The callee fix is offered when the callee is
  in another file, unless that file is the stdlib's.
- **JSON (`lib/errors/errors.ml`).** A `replace` edit in another file than its diagnostic's
  carries `"file"`. Edits in the diagnostic's own file keep the old shape, so no existing
  output changes.
- **Rendering.** A fix whose edits are all in one other file shows that file's lines,
  headed `fix (...), in <file>:` (relative to the cwd when under it).
- **Verification (`bin/fix_verify.ml`, `lib/resolver/resolver.ml`).** The child re-check
  reads each other edited file through a new internal `--fix-verify-overlay FILE=TMP`
  (an overlay table consulted by the resolver's one `read_file`), so the fix is tried in
  the program it was reported in and keeps `machine-applicable` when it clears the
  diagnostic. In a multi-file `--check-json` run an edit to a file that was not listed
  (a dependency on MARCH_LIB_PATH) downgrades the fix: nothing tried it as a project file.
- **`forge fix` (`forge/lib/cmd_fix.ml`).** Each edit goes to the file it names. The project
  run already applies only files under the project root; `forge fix PATH...` now applies
  only the files it was asked about. A dependency's signature is never edited.
- **LSP (`lsp/lib/analysis.ml`).** The quick-fix adapter edits the diagnostic's own
  document, so a fix with an edit elsewhere is left out of the diagnostic's `data` (filed
  as a follow-up: a multi-document WorkspaceEdit).

## Policy

The caller's project owns the callee: the fix is applied unasked when the callee is a
project file and the re-check is clean. A library callee (bastion's `Health.check`,
`IslandSocket.register_with_dataflow`) still gets the diagnostic and the shown fix, but
`forge fix` leaves the dependency alone; the library has to change its signature
(see `specs/todos/2026-12-04-capture-bare-callback-lint-at-definition.md`).

## Tests

- `forge/test/test_build_check.ml` "capture_into_pure fixes a callee in another file":
  a two-file lib project, `forge fix` rewrites the callee's header, a second run finds
  nothing.
- `forge/test/test_forge.ml` "a fix edit names its file": `parse_fix_line` routes each
  edit of a multi fix to its own file.
