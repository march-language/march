# `forge test` cannot build a test file that calls another by its module name

**Logged:** 2026-12-31. Present on main before `entry_module_reference`.

`forge test` compiles all test files as one program and takes the first as the entry
(`forge/lib/cmd_test.ml`, `run_files`). When `b_test.march` calls `ATest.one(1)`:

```
error: `ATest.one` (called from `__march_test_...`) is not a function in scope and not a runtime builtin
```

`import ATest` with a bare `one(1)` works, and so do both under `march test`, where each file is its own
entry. `march --check` accepts the call. The files are peers, so refusing it by alphabetical order would
be wrong; an entry of its own, empty, that loads every test file would fix it.

## Fixed

The user's decision: "Tests can get compiled to an empty main that imports everything. We can also have a test
helpers file in the test dir for shared functions."

- **The empty main** (`lib/driver/test_program.ml`). The compiler puts the test file it was given back into a
  module, beside the others, under a main module that exists only in memory. So `forge test` writes nothing, no
  name can clash with it, and `march test`, `--compile --test`, `--target js --test` and `--check` agree. A
  generated file would also have given a syntax error in the first file a vaguer message. The main module's
  `needs` line has what the test modules declare, which is the authority that a test run asks for.
- **Only where it matters** (`Test_program.needed`): another module refers to the test file, or another test
  file declares authority that it does not. With the main module always there, four test files of this repo
  stopped building ([fixed since](2026-12-31-entry-and-module-differ.md); it is always there now). A file that is
  nobody's business runs the same either way.
- **Tests in a module** (`Lower_tests`): a test could not call a module nested in its own (`Inner.up(1)`), nor,
  from a nested module, a function of the outer one. It could only in the first file.
- **No lost tests** (`Resolver.resolve_imports ~tests`): `duplicate_test_module`. No test files in this repo
  share a name within a directory.
- **One error, not two**: with a duplicate name or a missing import, a compiled test run also said that a
  module which is there "does not export" a name. The test files are now linked despite an error in loading one,
  and a duplicate name stops the run, as in `march test`. (`--check-json` still lists the second one for a
  duplicate name.)
- **The interpreter**: `forge test` puts `test/` on `MARCH_LIB_PATH` there too (`forge/march/cmd_test.march`,
  `forge/lib/cmd_test.ml`), with the same selection of files. Another test file's doctests are left to its own run.
- **`test_helpers.march`** counts as a helper in a selection although it is named like a test file, and
  `march test FILE` finds it without a library path.

Checked by running all 167 test files of the repo, compiled, with the compiler before and after: same output.

Tests: `test_forge_march`, "test files as modules" (both forge programs, compiled and interpreted);
`test/entry_module/{tests,duplicate,named_list}`, and `missing` in its `run.sh`.
