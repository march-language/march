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
All 3,177 March files in git were compared once by hand: no difference.
Some expected findings are written out, so a rule both sides lost shows too.
`test/test_stdlib_suite.ml` pins the corrected findings.

## Gaps closed afterwards

- **Code the rules never read.** Each walk ended in a wildcard (`_ -> ()`) and
  skipped lambdas, the rest of a block after `let?` or `let*`, `match do`, local
  functions, records, guards and more; `impl` methods, interface defaults,
  top-level `let`s and tests were never walked. All walks now go through one
  `children` function, and one `code_of` for declarations. Neither has a
  wildcard, so a new node does not compile until it is classified.
  `test_every_place` puts a `panic` in each place and wants every one reported.
- **`safety/partial-let-pattern`** was said here to be unable to fire. That was
  wrong: `let (Some(x)) = e`, in parentheses, parses, typechecks without a
  word, and panics. The rule now reads the whole pattern, and `let?` and `let*`.
- **`actors/annotate-state-fields`** could not fire: a field without a type is
  a syntax error. A type variable is not, and is what it reports now.
- `dead-code/unused-private-fn` counts a use in an interface default, a
  supervised child's `init` arguments and a `migrate` clause.

## Limits

- The linter reads one file at a time. A constructor from another file is taken
  to match, so a partial pattern on it is not reported.
- `style/prefer-pipe` counts an operator as a call, so `a + b + c + d` is "three
  nested calls". That was so before.
