# An alias in one module changes a dotted module name in another

**Logged:** 2026-12-31. Present on main before `entry_module_reference`.

`alias Own as App` in module `Aliased` makes `App.Router.go(1)` in the entry compile as `Own.Router.go`:

```
error: `Own.Router.go` (called from `main`) is not a function in scope and not a runtime builtin
```

`--jit` stops with an internal compiler error and JavaScript with a `ReferenceError`. The interpreter is
right. Program: `test/entry_module/accept/names_alike` with `aliased.march` of `accept/alias_alike` added
and called from the entry.
