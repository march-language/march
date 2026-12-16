# `[P2]` Interpreter-mode `forge test` runs the stdlib's doctests in every project test file

Found 2026-11-04 testing depot on v0.7.0. `MARCH_TEST_INTERPRETER=1 forge test` in depot ran
121092 tests across 50 files, 366 of them failing. Run alone, `test/test_between.march` runs
441 tests on v0.6.0 and 2398 on v0.7.0. The difference is march's own stdlib doctests, which
0.7.0 runs inside each project test file. Still true on main (5ea851f2).

Two things then go wrong, neither of them the project's fault:

> **Re-checked 2026-11-09 on `c3cd49c76`: the shared-state half is fixed** (most likely by
> `066709110`, a fresh interpreter runtime per file,
> `specs/progress/2026-11-03-march-test-fresh-runtime-per-file.md`): two test files that both
> use `Vault.new("counters")` pass, 4808 tests across 2 files. **Still open:** the stdlib's
> doctests (about 2,400) run in every project test file, in that file's scope. A test file
> declaring `fn identity(a, b, c)` fails `doctest identity (1)` with "arity mismatch: expected
> 3 args, got 1". (depot's exact `filter` shadowing is now refused earlier, as
> `[prelude_collision]`.)

- ~~**Shared state across files.**~~ (fixed, see above) One interpreter process runs every file. The `Vault.*` and
  `Config.fetch` doctests use fixed table names (`Vault.new("counters")`, `:test/:port`), so
  from the second file on they see the earlier file's writes. `Vault.incr (1)` expected 1 and
  got 5, then 9. `Config.fetch (1)` expected `Err(KeyMissing(...))` and got `Ok(8080)`. That's
  49 of 50 files failing 7 doctests each.
- **Scope.** The doctests are evaluated in the test file's scope. In depot's
  `test_sqlite_compile.march`, a 3-argument `filter` shadows the prelude's, and
  `doctest filter (1)` fails with "arity mismatch: expected 3 args, got 2".

Expected: a project's `forge test` runs the project's tests and its own doctests, not the
stdlib's. If stdlib doctests are meant to run there, they need a fresh environment per file
and the stdlib's own scope.

depot's CI moved to the compiled suite (depot#7) to stay green on v0.7.0.

## Decision (2026-11-23, owner)

No: interpreter-mode `forge test` runs only the project's own tests and doctests. Filter
`collect_docs` in `lib/eval/eval.ml` (`run_doctests`) by whether the declaration's file belongs
to the project.

## Fixed (2026-12-16)

`Eval.run_doctests` takes a `keep_file` predicate and `collect_docs` drops a documented
function whose source file it rejects. `march test` (`bin/main.ml`) passes "not a stdlib file"
(`Typecheck_builtins.file_is_stdlib`) for a project's test file, so the run has the file's own
tests and the doctests of the project's code: the test file, and the modules loaded from the
source directory and `MARCH_LIB_PATH` (the project's `lib/`, and its dependencies, which the
loader cannot tell apart from it). A file with one test and one doctest of its own
`identity(a, b, c)` ran 2486 tests with 2 failures before; it runs 2 now.

The stdlib's doctests still run from the stdlib's own files: when the test file is under
`test/stdlib/` beside the stdlib (`file_is_stdlib_test`) or is a stdlib file, every doctest is
kept. CI's REPL-based check (`scripts/check-stdlib-doctests.py`) does not go through this path
and is unchanged.

Tests (`test/test_eval.ml`, group `march_test_cli`): "project test file skips stdlib doctests"
(fails without the fix with "arity mismatch: expected 3 args, got 1"), "stdlib test file keeps
stdlib doctests", and "fresh runtime per test file", which now carries its `Vault.incr`
doctests in the two test files instead of borrowing the stdlib's.
