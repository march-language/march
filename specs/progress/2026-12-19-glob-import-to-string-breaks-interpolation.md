# `[P2]` A glob import of a module that exports `to_string` breaks string interpolation (2026-12-19)

**Fixed (2026-12-20).** The parser's `desugar_interp` (`lib/parser/parser.mly`) now emits each
hole as a call of `$to_string` (`Ast.interp_to_string`), not the bare `to_string`. The lexer has
no identifier starting with `$`, so no program can bind it; it joins the `$float_to_int` family
in `Ast.unshadowable_builtins`, which every engine binds to the builtin itself: the
typechecker's base env, the interpreter's builtin tail, and lowering's `resolve_use_alias`
(which emits the bare builtin `to_string` after any user binding is out of the way, so the JS
target gets it too). Lowering routes the hole through the Show dispatch exactly as it did the
bare name (`lib/tir/lower_expr.ml`), so a type's `impl Show` still prints it on every backend.

The passes that recognise a hole by its callee match the new name: the ~H lowering and CSRF
detection (`lib/desugar/desugar.ml`), the template scanner (`lib/ctxesc/scan_templates.ml`)
and the formatter's `"${...}"` reconstruction (`lib/format/format.ml`). A `to_string(e)` the
program writes inside a `++` chain is therefore no longer mistaken for a hole by them.
`lib/refinecheck/refine_term.ml` resolves any `unshadowable_builtins` alias as its builtin
(with no user binding in scope), so the termination graph still sees the hole reach Show impls;
`$float_to_int` and friends, which it used to leave unresolved, are now trusted builtins.
User-facing text names the callee as written: `Ast.source_name` maps an alias back to its bare
builtin for the refine graph's call sites (the reflection report's "dispatches to ... (via
to_string)") and the typechecker's "argument #i of `f`" and tail-call messages.

Behaviour change: inside a module that declares its own `fn to_string`, an interpolation used
to call that fn (and so failed to typecheck for every other type). It now uses the builtin
(Show) like everywhere else; a bare `to_string(x)` the module writes is unchanged. A user
top-level `fn to_string` was already refused (`prelude_collision`).

Tests: `test/imports/glob_to_string_interp.march` (`use Json.*`, `use Toml.*`, `use Yaml.*`
with interpolation, plus a module with its own `to_string` and `impl Show`), run interpreted,
compiled and on the JS target against `.expected` by `test/dune`;
`test/imports/use_yaml_toml.march` now interpolates instead of using `++`.

Not fixed here, filed: `specs/todos/2026-12-20-glob-imported-to-string-bare-call-compiled-builtin.md`
(a bare `to_string(v)` under `use Json.*` calls `Json.to_string` interpreted but the builtin
compiled).

---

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
