# restrict: diagnostic spans, the `let?` hint, and the interpreter's layer memo

Four bugs from `specs/todos/2026-11-19-ocap-p5-restrict-follow-ups.md` (the perf and coverage
items stay open there).

- **`cap_restrict` caret on the wrong same-named call.** The restrict walker
  (`record_restricts`, `lib/typecheck/typecheck_caps.ml`) found a free reference's span by name
  in `Calls.calls_in_expr`, which has no scoping, so a block that called a local `fn go` and
  later the top-level `go` got the caret on the local call. The spans now come from
  `free_var_sites` (`lib/typecheck/typecheck_types.ml`), a walk with `free_vars_expr`'s scoping
  that returns each free reference's own span. Test: `test/errors/cap_restrict_6.march`.
- **A function used as a value was reported at the `restrict` keyword.** A value reference is
  in no call list, so it had no span. `free_var_sites` lists value references too. Tests:
  `test/errors/cap_restrict_7.march`, and `cap_restrict_4` (its caret moved from the keyword to
  `File.read`). A spawned actor is still reported at the keyword (its name is a constructor).
- **The `let?` hint printed non-ASCII strings as byte escapes.** It rendered a string literal
  with OCaml's `%S`. It now prints March source: only `"`, `\`, newline, tab and CR are
  escaped. Test: `test/errors/type_mismatch_60.march`.
- **The interpreter's `restrict_layers` memo grew without bound.** It is emptied at each
  `eval_module_env` run and when it reaches `Eval.restrict_layers_cap` (1024) entries; a layer
  is a pure function of its key, so a dropped entry costs one rebuild. Test:
  `restrict layer memo is bounded` in `test/test_eval.ml`.

Each test was seen failing before its fix.
