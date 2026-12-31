# The REPL cannot `:load` a program whose libraries call each other

**Logged:** 2026-12-31. Present on main before `entry_module_reference`.

`:load entry.march` in `test/entry_module/accept/library_cycle` says "Unknown module `Right`", then
"loaded entry.march"; `march entry.march` runs. The REPL checks the modules one at a time, and neither
can go first. `:load` of an entry that names itself inside a nested module (`App.Colour` in `App.Inner`,
`accept/entry_itself`) fails the same way.
