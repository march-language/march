# `march dap`: dependency grants are read once, at server start

Logged 2026-11-23 by ocap phase 6, Task 5 fix round 1 (review M4).

`march dap` installs the dependency grants (`--dep-grants FILE`, else `MARCH_DEP_GRANTS`) once,
when the server starts (`bin/main.ml`, the `dap` branch). A DAP `launch` request carries no
grants: `lib/dap/dap_session.ml` reads only `program` from its arguments, and `make_program`
receives only the path. So an editor that sets `MARCH_DEP_GRANTS` in a launch configuration's
`env` gets the grants of the server's own environment.

`march dap` also loads no `MARCH_LIB_PATH` modules, so a dependency's code is not on the
debugged program's path today. Grants matter only for a program that is itself inside a
granted root (the `test/dap` case).

What to do: pass the launch arguments to `make_program`, read `env.MARCH_DEP_GRANTS` (and
`MARCH_LIB_PATH`) from them, and reinstall the grants per launch with `Dep_grants.set_active`.

## Fixed (2026-12-16)

`Dap_session` keeps the string-valued entries of the `launch` request's `env` object and hands
them to the factory (`make_program ~env path`). In `bin/main.ml` the `dap` branch applies
`MARCH_LIB_PATH` and `MARCH_DEP_GRANTS` from them with `Unix.putenv` before it builds the
program, and, when either was given, reloads the grants and reinstalls them with
`Dep_grants.set_active` (`--dep-grants FILE` on the server's command line still wins). A bad
grants file fails that launch with a stderr `output` event; the server keeps running. Other
`env` entries are not applied.

`make_program` now also resolves imports as a run does (`resolve_imports`, then
`Desugar.link_program`), so modules beside the program and on `MARCH_LIB_PATH` are loaded;
before, `march dap` loaded none. A resolver error fails the launch the same way.

Behaviour change that follows from it: a debugged program that itself sits in a granted library
root is now refused with `[dep_module_conflict]`, exactly as `march FILE` refuses it. The old
`test/dap` case relied on that layout; it now uses a dependency in its own granted root.

Tests (`test/dap/test_dap.ml`): "dependency grants honoured" (server environment) and "launch
env: lib path and grants" (launch `env` only; fails without the fix).
