# `march check` refuses a call of an imported zero-argument function that `march --check` accepts

**Logged:** 2026-12-31. Present on main before `entry_module_reference`.

`own.march` has `fn seven() : Int do code(Red) end`, `imported.march` has `import Own` and calls
`bump(n) + seven()`, and the entry calls `Imported.go(1)`:

```
march check entry.march
./imported.march:3:36: error: expected `() -> Int` but got `Int`. [type_mismatch]
```

`march --check entry.march` accepts it and the program runs. To reproduce, change `code_of_red(n)` to a
function without parameters in `test/entry_module/accept/names_alike`.

## Fixed 2027-01-02

`f()` on a local value of unknown type makes the value a thunk, `() -> r`. A named function with no
parameters is typed as its result, so named functions are left out of that rule: those in `fn_arities`, and
qualified names. The bare name of an imported function is in neither until its module has been checked.
A type of one name in the entry and in a library changes the order, so that the importer went first, and
`seven()` was settled as `() -> Int` against the definition's `Int`.

The rule now also leaves out a name bound to the placeholder of a function without parameters
(`names_zero_arg_fn`, `lib/typecheck/typecheck.ml`).

Test: `nought()` in `test/entry_module/accept/names_alike`.
