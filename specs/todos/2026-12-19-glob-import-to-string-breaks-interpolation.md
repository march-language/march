# `[P2]` A glob import of a module that exports `to_string` breaks string interpolation (2026-12-19)

Found while writing the fixture for PR #1581 (`use Yaml.*` / `use Toml.*`).

A glob import of a module that exports `to_string` (`use Json.*`, `use Toml.*`, `use Yaml.*`)
breaks string interpolation in the importing module. `"${x}"` desugars to an unqualified
`to_string` call, the glob binding shadows the prelude one, and the compiler reports "expected
`JsonValue` but got `String`". Interpolation should call the prelude `to_string` by its
qualified name, not whatever `to_string` is in scope.

Repro (on main before #1581 with `use Json.*`; with `use Toml.*` after it):

```
mod U do
  use Toml.*
  needs IO.Console
  fn main() do
    let n = 42
    println("x = ${int_to_string(n)}")
  end
end
```

`expected TomlValue but got String ... This is argument #1 of to_string.`
`test/imports/use_yaml_toml.march` uses `++` instead of interpolation to stay clear of it.
