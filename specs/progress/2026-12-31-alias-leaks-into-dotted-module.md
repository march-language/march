# An alias in one module changes a dotted module name in another

**Logged:** 2026-12-31. Present on main before `entry_module_reference`.

`alias Own as App` in module `Aliased` makes `App.Router.go(1)` in the entry compile as `Own.Router.go`:

```
error: `Own.Router.go` (called from `main`) is not a function in scope and not a runtime builtin
```

`--jit` stops with an internal compiler error and JavaScript with a `ReferenceError`. The interpreter is
right. Program: `test/entry_module/accept/names_alike` with `aliased.march` of `accept/alias_alike` added
and called from the entry.

## Fixed 2027-01-01

It was wider than the report. With `alias Own as List` in a library, `List.length([1, 2])` in the entry
called `Own.length` in native, `--jit` and JavaScript builds: no error, and garbage printed. A nested module's
own `Tools.length` was taken over by another module's `alias ... as Tools` in the same way.

`Lower_state._module_aliases` holds every module's aliases, first one wins, as a fallback for a name
that the module's own table does not know. It was asked before anyone looked at whether the name is a
real one. `names_declared_member` now looks first: a dotted name that the program or the stdlib declares,
as seen from the module being lowered, is never rewritten through another module's alias.

Test: `test/imports/alias_of_real_module` (interpreted, native, JavaScript).
