# `[P2]` Two imports binding one name: the later wins interpreted, the first compiled (2026-12-21)

**Fixed (2026-12-22).** Every import a program makes now goes through one place,
`lib/tir/lower_imports.ml`, which binds names as the typechecker does: in declaration order,
the later import replacing the earlier; a nested module's import replacing the one it
inherits; only the members the selector names (`.*`, `.{f}`, `only:`, `except:`, nothing for a
bare `use M`); never a private member, and an `@[stdlib_internal]` one only from the standard
library; never over the module's own fns, for that module or the modules nested in it.

- The members come from the declarations (`Lower_imports.build_index`), not from the fns
  lowered so far. Under `--jit` the stdlib is precompiled, so `use Json.*` in a nested module
  found nothing and `parse(..)` was an internal compiler error.
- Impl bodies are lowered in Pass 1, before any import had been read, so a bare imported name
  in an `impl` method was "not a function in scope" on every compiled backend. Pass 1 now
  walks the imports too. An inherited interface default is not written in the impl's module,
  so it sees none of them.
- A nested module that calls an entry fn or a prelude fn by its bare name no longer gets
  whatever another module imported under that name (`Lower_state.is_top_level_fn` comes
  before the program-global `_use_aliases`).
- A module nested inside the importing one is preferred over a top-level module of the same
  name only when it really is nested there; `Pk.Aa` loaded as its own module is not.
- The stdlib's code never sees the program's imports (the REPL's, which are in scope from the
  start of each fragment).
- REPL JIT: `use` at the prompt goes through the same member list. A later `fn pick` or
  `let pick` at the prompt now replaces the imported name; it used to keep calling the import.
- Interpreter: `use A.*` then `use B.*` bound `B`'s private `f` over `A`'s public one.
  Bulk imports now skip what the typechecker does not import (`Eval.importable`).

Tests: `test/imports/later_import_wins/` run interpreted, compiled and on the JS target by
`test/dune` and under `--jit` by `test_jit`; `test_jit` "a prompt binding replaces an imported
one (JIT)".

Not fixed here, filed: `specs/todos/2026-12-22-use-position-in-module.md`.

---

Found while fixing `specs/progress/2026-12-20-glob-imported-to-string-bare-call-compiled-builtin.md`.

```
mod H do
  mod P do
    use Json.*
    use Toml.*
    needs IO.Console
    fn run() do
      match parse("y = 2") do
        Ok(_) -> println("toml")
        Err(_) -> println("json or err")
      end
    end
  end
  needs IO.Console
  fn main() do P.run() end
end
```

`march h.march` prints `toml`: the typechecker and the interpreter bind the bare `parse` to the
later import, `Toml.parse`. `march --compile` prints `json or err`: the nested-module `DUse`
handler in `lib/tir/lower.ml` (`register_aliases`) and the entry-level `register` write the
module's import table first-wins, so `Json.parse` stays. A nested module's table also starts as a
copy of its parent's, so a parent's import beats the module's own import of the same name.

Builtin-named functions already take the later import (the fix above). Doing the same for every
name also needs `register_aliases` to honour the selector (it registers every member for a bare
`use M`, for `.{f}` and for `except:`) and member visibility, or a later `use M` would start
shadowing real bindings. Check every backend (interpreted, `--compile`, `--target js`, REPL JIT)
and run `scripts/oracle-base.sh ir`.
