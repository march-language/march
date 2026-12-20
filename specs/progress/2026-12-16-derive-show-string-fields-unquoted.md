`[P3]` `derive Show` prints a String field unquoted.

Found 2026-12-16 while quoting Strings inside List / Option / Result / tuple
(`specs/progress/2026-12-16-to-string-container-strings.md`).

```march
type D = D(String)
derive Show for D
println(D("a"))      -- D(a)
println([D("a")])    -- [D(a)]
```

The same type without the derive prints `D("a")` (the structural printer quotes), and since
2026-12-16 `["a"]`, `Some("a")` and `("a", 1)` quote too. The derived impl
(`lib/desugar/desugar_derive.ml`, the `"Show"` arm) calls `Show.show(field)`, and `show` on a
String is the identity. A derived record impl has the same shape.

The fix is probably one line per field: emit `__show_elem(f, Show.show(f))` (the stdlib-only
builtin the prelude container impls use), plus letting desugared code call a stdlib-only
builtin. It changes printed output, so it needs an owner decision and a CHANGELOG `Changed`
entry; it was left out of the 2026-12-16 change because that decision named containers only.

## Fixed (2026-12-20)

The owner decided to quote (the request to fix the print todos settled it). A derived `Show`
now prints each field as `$show_elem(f, Show.show(f))` (`lib/desugar/desugar_derive.ml`, the
`"Show"` arm, constructor and record shapes alike). `$show_elem` is a new
`Ast.unshadowable_builtins` alias of the stdlib-only `__show_elem`, so a user module's
generated impl reaches the builtin while user code still cannot call `__show_elem` by name,
and no user fn can capture the call. The three engines already implement `__show_elem`
(interpreter builtin, `march_show_elem` in the C runtime, the JS emitter), so no backend
changed.

`D("a")`, `E(1, "x")`, `R { name = "bob", n = 3 }`, `[D("a")]`, `Some(D("a"))`, a nested
derived record, and a String reached through a type parameter (`Box("s")`) now print quoted
and escaped; non-String fields are unchanged. Checked interpreted, `--compile`, `--target
js` and the REPL JIT.

Tests: `test/native/derive_show_strings.march` (one `.expected`, diffed interpreted,
compiled and under node by `test/dune`). Existing test expectations that pinned the bare
form were updated. `specs/lang/interfaces.md` documents the quoting and its `show(u1)`
example now shows the quoted record.
