# A library module that refers to the entry module is refused in type checking

**Symptom.** `App.bump(...)` in `helper.march`, where `App` is the program: `march --check` accepted
it, the interpreter stopped with "unbound variable: App.bump", and the native build failed. A bare
`bump(...)` compiled and failed when interpreted
([todo of 2026-12-25](2026-12-25-bare-name-resolves-across-modules.md)).

**Cause.** The driver unwraps the entry module: its declarations are the program's top level, under
bare names. The typechecker binds them a second time under the module's name (pass 1b of
`check_module_core`), for its siblings. No later stage does.

**Decision (the user's).** "That should be a type error." The other option was to make the calls
work, as two library modules in a cycle do.

**Change.** `lib/typecheck/typecheck_entry.ml` walks the library modules of a desugared program with
their scopes and finds each name that can only mean the entry's. `check_module_core` runs it, so
every mode gets the same answer; the REPL asks through `Typecheck.entry_references` before it loads
a file. The walk is by scope, not by lookup in the environment, because the environment holds the
entry's names for every module.

- **Which module is the entry.** The checked module, when it has `main`, `app` or tests, or is being
  built. `march check A B ...` (which `forge check` runs) wraps its files as siblings; there each
  listed file with a `main` is the entry of the modules that it reaches.
- **Which modules are that entry's libraries.** The ones it uses, directly or through others, and one
  with an `impl` for the entry's own type or interface. The driver loads more: a file beside the entry
  with an `impl` or tests is loaded unused, and may be another program that imports this one
  (`forge/tasks/test_registry.march` beside `forge_registry.march`). Of those only the module-level
  `let`s count, with the functions they call, since the interpreter runs them at start.
- **What is not a reference to it.** A name that the library's own scope, its imports and aliases,
  another loaded module, the standard library or a builtin provides.
- **Other errors.** The other errors of a file with such a reference are left out: they may only be
  consequences (`test/typecheck_order/entry_referenced`).

**Programs in the repo that changed.** `test/imports/tq_ctor`, whose siblings import the entry: its entry
lost its `main`, so it is a library. `test/typecheck_order/entry_referenced` was refused before, for
the wrong argument.

**Test files.** A test file (by its name, with tests in it) is not an entry for this rule: `forge test`
builds a project's test files as one program that starts from whichever comes first
([fixed todo](2026-12-31-forge-test-first-file-is-the-entry.md)).

**With #1758.** That change, merged first, made calls to the entry's functions work. The user was asked
again and kept the type error. Its lowering, interpreter, capability and contract code stays: `Entry.f`
in the entry file and test files use it. One bug in it is fixed here: compiled, `App.bump` in a library
with its own nested `mod App` called the program's `bump` (`Lower_state._nests_entry_name`,
`test/entry_module/accept/names_alike`).

**Limits.** Checking `helper.march` alone, or opening it in an editor, cannot show the error: with
`helper.march` as the entry, `App` is an import. A library's own tests are looked at only in a test
run.

**Tests.** `test/entry_module` (alias `entry-module`), `test/errors/entry_module_reference_*`.
