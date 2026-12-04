# `march repl --grant` error handling (2026-11-19)

Found by the ocap phase 4 Task 7 review:

- `march repl --grant BAD` reports the launch error as `march: MARCH_GRANT is not
  a scope list: ...`, because the REPL passes the flag through `putenv`. It should
  name `--grant`, as `march --grant BAD file.march` does.
- A trailing `--grant` with no value falls through to the preload argument arm
  instead of reporting a missing value.

What to do: carry the grant's source into the launch error text, reject a
valueless `--grant`, and pin both in the REPL tests.

## Fixed (2026-12-04)

On checking, `march --grant BAD file.march` named `MARCH_GRANT` too (interpreter and
`--jit`), as did `march test --grant`: every `--grant` path set the variable with `putenv`,
and both launch-error builders (`stdlib/authority.march`, `runtime/march_authority.c`) name
the variable. The CLI now sets the grant through `set_grant_flag` (`bin/main.ml`), which
also sets the internal `MARCH_GRANT_FROM_FLAG`; the two printers every launch error goes
through, `cap_launch_fail` (`lib/eval/eval_builtins.ml`) and `march_cap_launch_fail`
(`runtime/march_runtime.c`), print `march: --grant ` in place of a leading
`march: MARCH_GRANT ` when it is set. A grant from the environment reads as before.

`march repl --grant` with no value exits 2 with `march: --grant needs a value: ...`.

Pinned in `test/test_authority_differential.ml`: `launch_entry` 3 (the REPL, JIT and
interpreter: `repl --grant 'IO.Console('` names `--grant`; a bare trailing `--grant`
reports the missing value) and 4 (`--grant BAD` with the interpreter and `--jit`; `march
test --grant IO.Clock` now reads `--grant grants IO.Clock`). Both were red before the fix.

`test/run_cap_conformance.ml` gives the REPL leg its grant as `--grant` and the other four
runtimes `MARCH_GRANT`, against one `.expected`; it now reads the REPL's leading
`march: --grant ` as `march: MARCH_GRANT ` before comparing (the rest of the line still
has to match), which `grant_malformed_launch_error` needed.
