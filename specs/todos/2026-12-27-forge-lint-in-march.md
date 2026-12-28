# `forge lint` in March

`forge/lib/cmd_lint.ml` has not moved to `forge/march/`. Its rules
(`lib/lint/lint.ml`) run over the compiler's syntax tree, and a March program
has no parser. The rest (the `.march-lint.toml` reader, the file walk, the
report) could move, but the rules are the command.

`forge audit` had the same problem and solved it by asking the compiler:
`march caps --declared` prints what the parser found
(`specs/progress/2026-12-27-forge-audit-in-march.md`). A compiler command that
runs the rules over a list of files and prints one finding per line would do
the same here. forge-march would then read the config, call it once, and
print the report. Like the audit, it needs the OCaml code as a fallback for a
pinned toolchain that does not have the command.
