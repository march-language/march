# `[P2]` A bare `to_string(v)` under `use Json.*` calls `Json.to_string` interpreted, the builtin compiled (2026-12-20)

**Fixed (2026-12-21).** `Lower_state.resolve_use_alias` kept every name in
`Defun.builtin_names` that the current module does not define, so no import could bind it.
That guard dates from when lowering had only the program-global alias table: another module's
`import Bytes` registered `to_string` there and hijacked a polymorphic `to_string(v)` in an
unrelated module (Depot's `Gate.is_blank` crashed). A builtin's name now resolves through the
current module's OWN import table (`current_module_aliases`), never the global one, so that
case stays fixed while the importing module gets the import.

Lowering registers a builtin's name in the module's table only when the import really binds
it, as the typechecker does (`register_builtin_import` in `lib/tir/lower.ml`): the selector
names it (`.*`, `.{f}`, `only:`, not `except:`, not a bare `use M`), the member is visible
(not private; `stdlib_internal` only from the stdlib), and a later import replaces an earlier
one (`use Json.*` then `use BigInt.*` binds `BigInt.to_string`). This applies in nested
modules and at the entry module's top level; a nested module inherits its parent's binding;
its own fn still wins. Imports typed at the REPL prompt (`Lower_state.repl_use_seed`) are
seeded into each fragment's module table for builtin names, so the JIT agrees too. The JS
target lowers through the same function. Interpolation is unchanged: it calls `$to_string`.

Builtin-named stdlib exports this reaches: `to_string` (Json, Toml, Yaml, Bytes, BigInt,
Decimal, Uuid, Char, Xml, Uri, IOList, Actor, Scope), `negate` (BigInt), `send` (Node, Udp),
`read_line` (IO, File, Process), `kill` (Process), `sha256`/`sha512`/`base64_*`/
`random_bytes` (Crypto), `list_append` (Uuid), `list_concat` (HttpClient). Names that also
have a prelude definition (`head`, `tail`, `compare`, `show`, `panic`, `println`, `is_nil`)
already resolved through the import at the entry level and now also do so in nested modules.

Tests: `test/imports/glob_to_string_bare.march` (Json, Toml, Yaml, BigInt `negate`, two globs,
`.{f}`, `only:`, `except:`, bare `use Json`, a module importing nothing, a module's own
`to_string`) and `test/imports/glob_to_string_bare_top.march` (entry-level globs, later wins,
nested module inherits), each run interpreted, compiled and on the JS target against
`.expected` by `test/dune`; `test_jit` "use Json.* binds bare to_string (JIT)".

Not fixed here, filed: `specs/todos/2026-12-21-later-glob-import-first-wins-compiled.md` (for
a name that is not a builtin, two imports binding it resolve to the FIRST compiled, the
LATER interpreted).

---


Found while fixing `specs/progress/2026-12-19-glob-import-to-string-breaks-interpolation.md`.

```
mod B do
  use Json.*
  needs IO.Console
  fn main() do
    let s : String = to_string(Number(1.5))
    println(s)
  end
end
```

`march b.march` prints `1.5` (the typechecker and the interpreter bind the glob-imported
`Json.to_string`). `march --compile` prints `Number(1.5)`: `Lower_state.resolve_use_alias`
keeps a name in `Defun.builtin_names` ("Preserve intrinsic names such as [to_string] against
import aliases like [Bytes.to_string]") whenever the current module does not define it, so the
glob import's alias is never consulted. The same holds for `use Toml.*` / `use Yaml.*` and any
other glob import of a module exporting a function named like a builtin. The typechecker's
choice (the import) should win on every backend; interpolation is not affected (it calls
`$to_string`).
