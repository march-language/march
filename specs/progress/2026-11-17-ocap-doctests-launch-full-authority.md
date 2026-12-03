# ocap: doctests run with the full authority, so a library's scoped `needs` is not enforced

Logged 2026-11-17 by ocap phase 4, Task 3 review (specs/plans/2026-11-15-ocap-p4-runtime-plan.md).

`march test` runs every documented function's `march>` doctests in the interpreter after the
file's tests (`Eval.run_doctests`, lib/eval/eval.ml). Doctests belong to every documented
function in the merged module, the stdlib's included, not to the test file, so they launch
as the REPL does: `("IO", false)`, the full authority, narrowed only by `MARCH_GRANT` /
`--grant`. Under the test file's own request 83 stdlib doctests failed (they need `Vault`,
`Env`, `Task`).

The cost: a library module whose `needs` line or `main` is scoped has its doctests run
unscoped, so a doctest that reaches outside the library's own request passes.

What to do: launch each documented function's doctests under the request of the module that
declares it (its `needs` line), not one launch for all of them; stdlib modules then get their
own lines, which is what their doctests need.

## Fixed 2026-12-02

`Eval.run_doctests` keeps one launch (the REPL's: full authority narrowed by
`MARCH_GRANT` / `--grant`) and runs each documented function's doctests inside
layers entered with `Authority.enter_fn`, restored afterwards even on a panic:

1. the declaring module's own `needs` line, as a `Layer(ByModNeeds(<module>),
   text, scopes)` (the `ByModNeeds` limit existed in `CapLimit` but nothing
   produced it until now). A module with no `needs` line requests nothing; a
   nested module inherits none, as the static check has it. Unscoped entries are
   enforced too: doctest bodies are never typechecked, so the static check that
   enforces an unscoped line on the module's code never sees them.
2. the function's own `needs` clause, as the same `ByFnNeeds` frame a call of it
   enters (so that call pushes nothing more).

Built once per module and per function. A run with no `Authority` loaded has
nothing to enforce with and is unchanged.

Regression test: `test/doctest_cap/test_dtcap.march`, run by test_eval.ml's
`march_test_cli` case "doctests run under their module's needs". Each of its
four doctests expects a refusal or an admission. On main three of them got
`Ok(true)`, `Ok(false)` and `Ok(())`: a read outside the module's
`IO.FileRead("/srv/")` scope, a read outside a function's `needs IO.Console`,
and a console check from a nested module with no `needs` line.

Stdlib doctests that failed under their module's request (24, in 5 modules,
none of which had a `needs` line). Each module got the line its functions use;
no doctest text changed:

- `Authority` (`needs IO.Console`): `Authority.check (1)`,
  `Authority.check_unmocked (1)`. Both examples check `IO.Console`.
- `Env` (`needs IO.Process`): `Env.get (1)`, `Env.require (1)`,
  `Env.get_int (1)`, `Env.get_bool (1)`, `Env.get_bool (2)`, `Env.is_set (1)`,
  `Env.require_int (1)`.
- `Task` (`needs IO.Spawn`): `Task.async (1)`, `Task.await (1)`,
  `Task.await_ms (1)`, `Task.await_unwrap (1)`, `Task.poll (1)`,
  `Task.await_many (1)`, `Task.await_many_ms (1)`, `Task.async_stream (1)`,
  `Task.async_stream_n (1)`, `Task.all_settled (1)`, `Task.scope (1)`.
- `Control` (`needs IO.Mut`): `Control.agent_apply_recording (1)`,
  `Control.agent_apply_recording (2)`, `Control.cert_floor (1)`. Their Vaults
  are named Mut cells.
- `Cluster` (`needs IO.Process`): `Cluster.from_env (1)` (reads
  `MARCH_CLUSTER_NODES`).

The "83 failures" this todo counted were under the test file's request; under
each module's own line it is these 24. Stdlib modules already carry `needs`
lines (`File`, for one). A user program calling `Env`, `Task` and `Cluster`
checks, interprets and compiles as before, and the full suite is green.
