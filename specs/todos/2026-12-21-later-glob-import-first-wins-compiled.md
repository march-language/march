# `[P2]` Two imports binding one name: the later wins interpreted, the first compiled (2026-12-21)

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
