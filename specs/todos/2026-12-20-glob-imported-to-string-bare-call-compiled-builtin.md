# `[P2]` A bare `to_string(v)` under `use Json.*` calls `Json.to_string` interpreted, the builtin compiled (2026-12-20)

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
