# `forge lint` runs in March

**Superseded** by `2026-12-27-forge-lint-in-march.md`: the rules run in March on
the March parser. `march lint` and `cmd_lint.march` no longer exist. The parse
error's place stayed.

Filed 2026-12-27, done 2026-12-30. Phase 4a of
`specs/plans/2026-12-30-forge-in-march-plan.md`.

The rules (`lib/lint/lint.ml`) work on the compiler's syntax tree, and a March
program has no parser. So the compiler runs them for it:

    march lint [--rule RULE=SEVERITY]... FILE...

It prints `march-lint 1`, then one finding a line: severity, file, line, column,
rule and message, with tabs in between. `forge/march/cmd_lint.march`
(`ForgeCmdLint`) reads `.march-lint.toml`, finds the files, asks once and prints
the report.

The rules are those of the toolchain the project uses, where they were those of
forge. The two are the same unless a project pins another March. A toolchain
without the command gets the OCaml code and the rules forge is linked with.

Fixed on the way: a file that does not parse was always reported at line 1,
column 0. The finding has the place where the parser stopped now.

Test: `forge/test/test_forge_march.ml`, "forge lint reports the same from both".
