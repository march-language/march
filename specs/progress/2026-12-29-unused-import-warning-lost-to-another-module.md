**Fixed: an unused import was not reported when another module uses the same name for something else**

Found while measuring the interface cutoff
(`specs/plans/audits/2026-12-29-interface-cutoff.md`).

```march
-- lib_a.march
mod LibA do
  fn helper(x : Int) : Int do x + 1 end
end

-- aa.march: LibA is never used here
mod Aa do
  import LibA
  fn one() : Int do 1 end
end

-- bb.march: its own `helper`, no import
mod Bb do
  fn helper(x : Int) : Int do x * 2 end
  fn two() : Int do helper(Aa.one()) end
end

-- entry.march
mod Entry do
  fn main() do Bb.two() + Aa.one() end
end
```

`MARCH_LIB_PATH=. march --check entry.march` prints nothing. Rename `Bb.helper` to `helper2` and
it prints the correct warning: "Unused import: nothing from `LibA` is used", in `aa.march`.

**Cause.** `env.import_idx` (`lib/typecheck/typecheck_env.ml`) is one mutable table shared by every
module of a check, keyed by the bare name an import binds. `record_use_noted`
(`lib/typecheck/typecheck.ml`) looks up each name used anywhere and marks every import entry under
it as used. So a use in `Bb` marks `Aa`'s import, if `Aa` was checked first. Whether the warning
appears therefore also depends on the order the modules are checked in.

**Why it matters beyond the warning.** It is a way for one module's body to change another module's
result, which a per-module typecheck cache would have to track.

**Fixed 2026-12-29.** Each module gets its own index: the `DMod` arm of `check_decl` starts it as a
copy of the enclosing module's (`copy_import_index`), so a nested module still marks its enclosing
module's imports, and nothing it imports leaks out. Fixture: `test/errors/unused_import_1.march`,
with a nested module that uses the outer import and must stay quiet.

On forgepm and its dependencies `march check` now reports five more unused imports. Each was deleted
and the project still checked, so none of the five is a false warning.
