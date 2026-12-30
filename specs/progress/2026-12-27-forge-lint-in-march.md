# `forge lint` in March

`forge lint` is now `forge/march/lint.march` (the `.march-lint.toml` reader,
the file walk, the report) over `forge/march/lint_rules.march` (the rules), on
the parser written in March (`selfhost/parse.march`). The OCaml code
(`lib/lint/lint.ml`, `forge/lib/cmd_lint.ml`) stays as the fallback.

**Two rules need types.** `safety/discard-result` and
`dead-code/unreachable-after-diverge` ask whether an expression has type
`Result` or `Never`. A new compiler command answers: `march lint-types LIST`
typechecks each file named in LIST and prints the spans of such expressions
(format: `Lint.types_text`). It is not run when both rules are off. A
toolchain without the command makes forge-march exit 3 before it prints
anything, and forge runs the OCaml code, as for `forge audit`.

**The rules now read the tree as written, in both versions.** The OCaml
linter read the desugared tree, and that gave wrong findings:

- `dead-code/unused-private-fn` on private functions in a nested module
  (desugaring renames their calls), and on ones used only in a match guard, a
  default argument or through `A.b`.
- Naming and documentation rules on functions the compiler generates.
- `style/prefer-pipe` on code that already is a pipeline. A chain of `++` counts
  as one call, however long.

**Two rules could never fire, and now do.** `style/de-morgan` looked for a
function named `!`, but the parser reads `!e` as `not(e)`.
`actors/no-spawn-in-handler` looked for a call to `spawn`, which has its own
node in the tree.

**Found on the way:** `Process.run` hung on a child with more than 64 KiB of
output (`2026-12-30-process-run-large-output.md`). `march lint-types` prints
more than that on a large project.

## Tests

`forge/test/test_lint_march.ml` runs both forges on the same projects and
compares stdout, stderr and the exit status: every rule, configurations,
`--strict` and `--all`, files that do not parse, links, a workspace, a
toolchain without `march lint-types`, and part of `stdlib` and `test/errors`.
All of the repository's files (1,698) were compared once by hand: no difference.
Some expected findings are written out, so a rule both sides lost shows too.
`test/test_stdlib_suite.ml` pins the corrected findings.

## Not covered

- Two rules cannot fire on a program that parses:
  `actors/annotate-state-fields` (a state field needs a type) and
  `safety/partial-let-pattern` (`let Some(x) = e` is a syntax error).
- The rules do not look inside lambdas, after `let?`, or in the arms of a
  `match do`. That was so before.
