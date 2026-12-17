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
