# A library module's bare call resolves to the entry module's function in the typechecker

**Logged:** 2026-12-25

A module loaded through `MARCH_LIB_PATH` can call a function that only the entry
module declares, by its bare name. The typechecker accepts it. The interpreter
then stops with `unbound variable`.

```march
-- lib/l.march
mod L do
  fn twice(n : Int) : Int do entry_helper(n) + entry_helper(n) end
end

-- b.march (entry)
mod B do
  needs IO.Console
  fn entry_helper(n : Int) : Int do n + 1 end
  fn main() do println(to_string(L.twice(1))) end
end
```

`MARCH_LIB_PATH=lib march b.march`: no type error, then
"The program stopped with a run-time error: unbound variable: entry_helper".

Expected: an `unbound name` error from the typechecker at `entry_helper` in
`l.march`. The entry module's top-level names should not be in scope inside a
module spliced in from another file.

Not checked: the compiled path, and whether a stdlib module behaves the same.

Found while scoping the ghost name check
(`specs/progress/2026-12-25-ghost-name-check-own-file.md`), which stays
conservative about this.

**Done 2026-12-30**: an `unbound_variable` error at `entry_helper`. The compiled path used to
resolve it, so only the interpreter failed. A stdlib module behaves the same. See
`2026-12-30-library-module-calls-the-entry-module.md`.
