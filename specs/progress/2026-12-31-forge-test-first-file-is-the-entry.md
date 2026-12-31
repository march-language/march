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

- **The first file.** #1758 (`2026-12-30-library-call-into-the-entry-module.md`) made the entry's
  functions known by their qualified name, which fixed the build. `entry_module_reference` then refused
  test files that call each other, so a test file is not an entry for that rule
  (`Typecheck_entry.test_file`).
- **The interpreter.** `forge test` did not put `test/` on `MARCH_LIB_PATH` with
  `MARCH_TEST_INTERPRETER=1` or `--coverage`, so `ATest.one(1)` and `Helper.three()` needed an `import`.
  `forge/march/cmd_test.march` and `forge/lib/cmd_test.ml` now give both ways to run the tests the same
  path, and the same selection of files.

The empty entry suggested above was tried and dropped. Two test files that both say `mod Tests` run today
when one of them is the entry; with an empty entry one is lost without a word. A first test file with
`mod List` would no longer build, and a syntax error in it gets a vaguer message.

Tests: `test_forge_march`, "test files that call each other" (compiled and interpreted, both programs);
`test/entry_module/tests`. What is left: `specs/todos/2026-12-31-test-files-as-peers-limits.md`.
