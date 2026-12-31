# `forge fix` and `forge query` run in March

2026-12-30. Round 1b of `specs/plans/2026-12-30-forge-in-march-plan.md`.

- `forge/march/cmd_fix.march` (`ForgeCmdFix`) ports `Cmd_fix` whole.
- `forge/march/cmd_query.march` (`ForgeCmdQuery`) ports `Cmd_query` for a
  project with no FFI section. With one, forge works the flags out in OCaml
  and runs the query itself.
- `forge query` ends with the compiler's own status, which can be 3, the
  status that hands the dependency check back. So the program now also writes
  `handed back` as the first line of the `--check-deps` file, and forge looks
  for it.

## A bug found in the OCaml code

`forge fix` applies only fixes to files of the project. It tested that with
the start of the path and no separator, so with a project at `app`, files of a
dependency at `app2` counted as its own and were edited. Fixed in both
(`Cmd_fix.inside`).

## Tests

`forge/test/test_forge_march.ml`, "forge fix makes the same edits from both"
and "forge query asks the compiler the same from both".
