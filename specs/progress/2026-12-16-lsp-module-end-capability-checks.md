# The editor's edit-time typecheck runs no module-end capability checks

Found 2026-11-10 (ocap phase 3, Task 7). The LSP typechecks each edit with
`Typecheck.check_module_with_env_full` over a seeded stdlib env (`lsp/lib/typecheck_cache.ml`).
That entry point stops after the declarations: it never runs what `check_module_core` runs at
the end of a module, so the editor shows no entry-module `needs` check (Check 1b at the entry), no
`main` grant (`cap_grant`, `cap_grant_exceeded`), no function `needs` bound (`cap_bound`), and not
the typecheck-side ceiling. `--check` reports all of them.

Phase 3 made the background TIR pass (`run_tir_pass`) report the full ceiling and host scopes, so
those two reach the editor. Simply running the module-end checks on the seeded env was tried and
over-reports: `cap_grant_exceeded` on a program `--check` accepts, and errors on an IO-free
program, because the seeded env's capability closures differ from a whole-module check's. The fix
is to find what the seeded env lacks (likely the stdlib's per-function closure rows) or to run
these checks in the background pass on a whole-module typecheck.

## Fixed (2026-12-16)

What the seeded env lacked was isolation, not closure rows. `Typecheck_cache.derive` gave each
analysis fresh `errors`, `type_map`, `fn_row_bodies` and a few refs, but shared every other
`Hashtbl.t` and `ref` of the cached stdlib env, among them the capability tables keyed by
function name (`cap_closures`, `own_cap_closures`, `body_cap_closures`, `fn_refs`,
`fn_bound_points`, `fn_grant_points`, `role_grants`, ...). The module-end checks read those
tables. So after one file with a `main` that reaches `IO.Console, IO.FileWrite` was analysed,
the next file's `main`, in a program with no IO, was reported as
`cap_grant: The program reaches IO.Console, IO.FileWrite`. That is the over-report the first
attempt saw (and it made 18 other LSP tests fail depending on test order).

Fix:

- `derive` copies every table (`Hashtbl.copy`) and re-creates every ref with the base's
  contents, so nothing an analysis writes reaches the cached base or the next analysis.
- `Analysis.analyse` checks the open file with `Tc.check_module_full ~seed_env:scratch`, the
  seeded whole-module check `march --check` uses (`check_module_core`), instead of
  `check_module_with_env_full`. Resolved dependencies are still layered with the incremental
  entry point and cached.

Test: `lsp/test/test_lsp_features.ml`, "edit-time module-end capability checks": `cap_bound`
and `cap_grant_exceeded` are reported with no TIR pass, their accept twins are clean, and an
IO-free program analysed after them has no diagnostic. It fails on the old code (no
diagnostic), and with only the `analyse` change (the stale `cap_grant`).

Not changed: the stdlib-mediated ceiling and host scopes still come from the background TIR
pass (`run_tir_pass`), as the two existing tests pin. Not measured: the per-keystroke cost of
the extra table copies and of the module-end passes; the `test_lsp_perf` budgets pass.
