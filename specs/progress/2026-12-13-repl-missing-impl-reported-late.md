`[P2]` REPL: a missing interface impl was reported on the next input, or never (2026-12-13)

Part of `specs/todos/2026-10-14-native-repl-quirks-found-by-doctests.md` (the "Also seen"
note). That todo stays open for its Vault display item and the `v` question.

## Symptom

```
march(1)> {a: 1} == {a: 1}
```

`==` needs `Eq` of an anonymous record, and no impl provides one.

- The interpreter REPL (`MARCH_REPL_INTERP=1`) printed `= true` for input 1. It then
  reported the missing impl on input 2, so an unrelated `let w = 5` failed and `w` stayed
  unbound.
- The native REPL printed `= true` and never reported anything.

## Cause

`Typecheck.infer_expr` does not check interface constraints. It queues them in
`env.pending_constraints`, and `discharge_constraints` checks them later. A module
declaration does that at its end. A REPL expression input called only `infer_expr`, so the
constraint stayed in the queue. That queue is a `ref` shared by every later input's
environment, so the next input that discharged (the interpreter REPL's `let`) reported
input 1's error as its own.

## Fix

New `Typecheck.infer_repl_expr`: it clears the queue, calls `infer_expr`, then calls
`discharge_constraints` for the input. All six REPL call sites in `lib/repl/repl.ml` (plain
input in both REPLs, `:type`, `:inspect`, and the two TUI paths) use it. The test helpers
that model the REPL (`test/test_helpers.ml`, `test/test_eval.ml`) use it too.

A constraint whose type is still a variable is skipped, as before.

## Tests

`test/test_eval.ml`, group "repl integration": "missing impl reported on its own input". It
feeds `{a: 1} == {a: 1}`, `let w = 5`, `w`, `1 == 1` and expects a type error, then `DeclOk`,
`5`, `true`. Checked by hand in both REPLs.
