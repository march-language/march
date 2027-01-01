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
