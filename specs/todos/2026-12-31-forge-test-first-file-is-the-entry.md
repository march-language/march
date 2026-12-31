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
