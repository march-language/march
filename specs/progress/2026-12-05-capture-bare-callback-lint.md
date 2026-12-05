# `capture_bare_callback`: flag a library's bare callback parameter at its definition

Logged 2026-12-04 as a todo (`capture-bare-callback-lint-at-definition`); done 2026-12-05.

## The problem

Since 0.9.0 (ocap 8c-2) a bare function type in a public signature captures nothing. A
library whose own body never passes a capturing closure compiles clean, and the first sign of
trouble is `capture_into_pure` in a *caller's* code, which the caller cannot fix (`forge fix`
won't edit a dependency, `specs/progress/2026-12-04-capture-fix-cross-file-callee.md`).
forgepm hit six of these against bastion and conduit main.

## What landed

- `lib/typecheck/capture.ml`: `lint_bare_callbacks` (a predicate on files, `None` = off). With it,
  `analyse` selects the same parameters the migration mode (`MARCH_CAPTURE_MIGRATE=1`) selects
  (`fixable_param`: a written bare position the capture variable would bound, at the top or
  inside a type that holds functions), only for public functions in the package's own files, and
  reports one `capture_bare_callback` warning per function at its first such parameter. The fix
  is `callee_fix` (parameter variables, plus the clause when the body runs them), the same edit
  a caller's `capture_into_pure` offers. When a selected parameter's set flows into the result
  (`sc_flows` to `sc_result`), the fix would leave the result short, so it is downgraded to
  maybe-incorrect: offered, not applied unasked.
- `lib/typecheck/capture_ty.ml`: whether a declared type holds a function value is looked up by
  the name the environment gives it, qualified when two modules declare one bare name (`A.Cfg`,
  `B.Cfg`), before falling back to the bare-name merge. Without it the lint flagged bastion's
  `IslandSocket.SocketConfig` and `Islands.Registry`, which hold no functions, because the
  stdlib's `ChannelSocket.SocketConfig` and bastion's `IslandSocket.Registry` do. Field types are
  still merged by bare name (written unqualified).
- Opt out with a written set: `needs ()` says "pure on purpose" (`fixable_param` skips any
  written set).
- `bin/main.ml`, `bin/flags.ml`: `--library` (also accepted by `march check`), which sets the
  predicate to the listed files (compile path: the entry plus `--check-json`'s files). Part of
  the `--check` CAS key, since a run without it must not satisfy one with it.
- `lib/errors/code.ml`: the code; `specs/lang/errors/capture_bare_callback.md` its page.
- forge: `Cmd_build.check_all ?library` (and its cache key), passed by `forge build` and
  `forge check` for `type = "lib"`; `Cmd_fix.collect_project_fixes ?library`, passed by
  `forge fix`. Not for an app's orphan modules: an app's public function is called from its own
  package, where the call site's `capture_into_pure` fix already edits it.
- Tests: `test/test_captures.ml` group "library lint (--library)": the warning and its fix, off
  without the flag, the maybe-incorrect tier for a function returning its callback, and a
  dependency's functions not reported under `march check --library` (shown to go red with the
  file predicate forced true).

## Measured (march main d2ddd0ac7 + this change)

- bastion main 35c2f17: 16 warnings (23 before the same-name fix: 7 were parameters of
  `IslandSocket.SocketConfig` and `Islands.Registry`, which hold no functions). They are the
  `Controller` render/action family, `Js.add_event_listener`, and parameters of
  function-holding types: `IslandHandler`, `Cmd(a)`, `List(Conn -> Conn)`, `ActionResult`,
  `ChannelRoutes`. `forge fix` applies some; bastion#27 fixes them all, after which
  `forge build`, `march check --library` and `forge test` (391) are clean.
- conduit main: 7 (`Conduit.register`, `register_default`, `register_cron`, `Cron.register`,
  `WorkflowRegistry.register`, `Backoff.custom`, `Schema.build`).
- depot 0.4.1: none. The stdlib is not checked with `--library`; its public functions write
  `needs c` except five browser `dom_*` functions.

## Left open

- Many of bastion's fixes are downgraded by verification: `forge fix`'s multi-file
  `--check-json` verifies each file's fixes in the program that file loads as the entry, which
  is not the program `forge build` checks (`specs/todos/2026-12-04-check-json-multi-file-vs-march-check.md`).
- The fix does not write the variable on a result that returns what the callback carries
  (bastion's `Cmd.map`); those are maybe-incorrect.
- A local helper function makes the pass think its parent runs what the helper's closures
  capture (`specs/todos/2026-12-05-capture-local-helper-runs-param.md`); bastion's `Cmd.map`
  worked around it.
- The LSP does not pass `--library`, so the editor does not show the warning.
