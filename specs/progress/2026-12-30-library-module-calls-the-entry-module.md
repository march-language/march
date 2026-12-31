# A library module can call the entry module

**Landed:** 2026-12-30.

```march
mod Helper do
  fn twice(n : Int) : Int do App.bump(App.bump(n)) end     -- `App` is the entry module
end
```

`--check` accepted this. The interpreter stopped with "unbound variable: App.bump", and compiling
failed with "`App.bump` is not a function in scope and not a runtime builtin".

## Cause

The driver splices every other module into the program as a `mod`, but unwraps the entry module: its
declarations are the top level, and `bump` is defined under that bare name. The typechecker binds
`App.bump` as well, for siblings. Nothing after it did.

## Why it is supported, not refused

- Two library modules that call each other work in every backend, and `specs/lang/capabilities.md`
  says that the module sort "tolerates cycles rather than rejecting them".
- The typechecker binds the entry's members below its name "exactly as a wrapped sibling would be"
  (`check_module_core`, pass 1b), the driver lets an entry `mod Crypto` stand in for the stdlib's so
  that siblings reach it, and the typecheck layer has a rule for a dependency that refers to the entry.

The language reference did not say. It does now (`specs/lang/modules.md`, "Modules that use each other").

## Fix

`App.f` stays spelled `App.f` in the program, and each stage reads it as the entry's `f`. A desugaring to
the bare name cannot work: the calling module may have its own `f`, or a parameter `f`.

| Stage | Where |
|---|---|
| Interpreter | `eval_module_env`: `App.f` is bound from the start to a value that finds `f` when it is called. A library's module-level `let` that calls the entry before its turn evaluates the entry's declarations early, each `let` once (`entry_early`) |
| Lowering | `resolve_use_alias` leaves `App.f` alone; `Lower_decls.bind_entry_refs` binds it after every function is lowered, renaming a local `f` that would capture it. Imports, default arguments, and entry functions named like a builtin or an interface method go through the existing tables |
| Typechecker | the entry's nested modules are bound below its name too (`under_entry_name`); another file's module is checked without the entry's bare names (`without_entry_fns`) |
| Capabilities | `Cap_rows.known_key`; an import of the entry is resolved at the end, by what it uses (`check_deferred_imports`) |
| Refinements | `Refine_resolve.resolve_def_key`, through `known_key` |
| REPL | modules that use each other are checked, evaluated and compiled as one group (`load_module_cycles`). A preloaded file that its imports call into is loaded as a module and then imported, so its private functions are not in scope at the prompt |

## Other problems found and fixed

- A capability reached through `App.f` did not count towards `main`'s grant.
- `M.f` typechecked when the program's module `M` has no `f` and something else in scope is called `f`
  (a builtin, the prelude's, the entry's private `f`). Two library modules had this too.
- `App.speak`, for a method of an interface in `App`, passed the check and ran compiled, but not interpreted.
  Methods are not callable through a module, by decision
  (`2026-08-03-interface-method-names-qualifiability-disposition.md`), so it is an error at the call now.
- In the entry file, `App.f` inside a nested module that has its own `f`, or under a parameter `f`,
  meant the nearer one (`strip_entry_self_qual`).
- The REPL could not load two modules that call each other.

## Module-level `let`s

`App.limit` stays an error, as it is between two library modules in a cycle: an unannotated `let` has a type
only once its module is checked. The message now says so and gives the two fixes.

## Two things to keep in mind

- `under_entry_name` adds constructor keys (`App.Msgs.Cold`). `Typecheck_caps.schema_hash` folds over every key
  a constructor has, so it skips these; otherwise a message type in a nested module of the entry would get another
  wire schema than a build without this change gives it. `test/entry_module/accept/wire_schema` pins the hashes.
- A module that the compiler generates for the entry's declarations (an `@[remote]` actor's, a protocol's) has no
  source file. It is the entry's (`Typecheck_layer.from_other_file`).

## Relation to the early-use check

`specs/progress/2026-12-28-early-use-of-a-generic-function-unchecked.md` compares a call into the entry module
with the function's definition, annotated or not. This change needs it: without it a call with a wrong
argument type would now compile and run.

## Tests

`test/entry_module` (dune `runtest`): one program with every form of call, run interpreted, native, with
`--jit`, as JavaScript and in the REPL; programs that must be refused by check, run and compile alike;
two test files that call each other through a helper. `scripts/test-wasm-islands.sh` runs the same program
as wasm32.
