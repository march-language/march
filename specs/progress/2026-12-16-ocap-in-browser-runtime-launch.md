# ocap: the in-browser March runtime has no launch

Logged 2026-11-17 by ocap phase 4, Task 3 review (specs/plans/2026-11-15-ocap-p4-runtime-plan.md).

The in-browser March (`docs/assets/march.js`, `march_compile.js`, `march_stdlib.js`, rebuilt by
`scripts/build-browser-repl.sh` / `gen-browser-repl.yml` after each merge) evaluates programs
without calling `Authority.launch_init`: nothing sets a launch authority there, so the "Try
it" REPL and browser-run programs have no launch layer, and a scoped `main` request is not
enforced in the browser.

What to do: have the browser driver launch the way `lib/repl/repl.ml`
(`launch_repl_authority`) does for the REPL (`"IO"`, unscoped) and the way the program
pipeline does for a compiled entry (`main`'s request), and add a case to
`scripts/browser-repl-smoke.js` that a scoped `main` refuses outside its request.

## Done 2026-12-16

`js/march_browser.ml` now launches:

- the session, when the stdlib is loaded: `Eval.eval_module_env ~launch:(repl_request, false)`,
  the terminal REPL's request (every kind, unscoped). The request string moved to
  `March_ast.Cap_request.repl_request` so both drivers share it.
- a `main` that declares `needs ...`: `Eval.launch_authority` with
  `Cap_request.request_of_main`, before `main` is called, and the session's launch again
  afterwards (in a `Fun.protect`, so a `main` that panics does not leave the session narrowed).
  A `main` with no clause keeps the session's authority: a session has no module `needs` line.

Test: three cases in `scripts/browser-repl-smoke.js`. A `main` with
`needs IO.Console, IO.Mut("allowed")` that opens the Vault `"other"` printed `made` on the old
bundle and is now refused by the launch grant; the next input opens `"other"` again and
succeeds. Run against a bundle built with `scripts/build-browser-repl.sh --out DIR`
(72 cases pass). `docs/assets` is bot-owned and was not regenerated here.

Not looked at: the live compiler (`march_compile.js`, the Tetris playground), which compiles
to JS and runs the JS runtime's own launch path rather than this interpreter.
