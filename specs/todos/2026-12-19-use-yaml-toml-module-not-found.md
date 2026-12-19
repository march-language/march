# `[P2]` `use Yaml.*` and `use Toml.*` fail with "Module not found" in a plain compile (2026-12-19)

Found while testing the stdlib fuzz plan's Task 13 (PR #1572).

```
mod U do
  use Yaml.*
  needs IO.Console
  fn main() do println(Yaml.to_string(YInt(1))) end
end
```

`march u.march` (and `march test` / `march --compile --test` on `test/stdlib/test_yaml.march`)
fails with ``Module `Yaml` not found (looked for `yaml.march` in the source directory).
[import_unresolved]``. The same with `use Toml.*`. `use Json.*` works.

Cause: `lib/resolver/resolver.ml`'s `stdlib_module_names` (the list that suppresses the
not-found error for imports the bundled stdlib serves) lists `Json` but not `Yaml` or `Toml`,
and probably other stdlib modules too. `test_stdlib_march.exe` does not go through the resolver,
so the stdlib tests pass there. A file that happens to sit in a directory containing some
`yaml.march` resolves it, which hides the bug in ad hoc runs.

Fix: derive the list from the stdlib directory's `mod` declarations instead of maintaining it by
hand, or at least add every module `stdlib/` declares, with a test that `use M.*` compiles for
each.
