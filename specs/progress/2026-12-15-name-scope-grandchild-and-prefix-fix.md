# Name scopes: a grandchild cannot widen past its parent; quoting fix only for `prefix` (2026-12-15)

From the "Also open" section of `specs/todos/2026-11-13-name-scope-bypasses.md` (the rest of
that todo stays open).

**Grandchild widening.** A nested module's name scope was judged against the union of every
enclosing module's scope, so `Outer prefix("w.")` > `Mid prefix("w.x.")` > `In prefix("w.")`
was accepted, and `In` could register `w.y`. The env now keeps a stack of each enclosing
module's own `needs` declarations (`need_scope_stack`, innermost first), and
`Typecheck_caps.check_name_scopes` judges a nested module against the nearest level that
declares the capability. Each level was judged against the one above it, so the nearest is
the narrowest. Now: "This `needs` gives `IO.Registry(prefix("w."))`, which is wider than the
enclosing module's `IO.Registry(prefix("w.x."))`." Pinned in `test/test_compiler.ml`
`name_scope_nested_cannot_widen` (a reject and an accepted control).

**Quoting fix.** The parser offered `prefix(w)` → `prefix("w")` for every option written with
an identifier argument, so `no_redirects(w)` got `no_redirects("w")`, which is still invalid.
The fix (and the "Quote it" hint) is now offered only for `prefix`, the one option that takes
a string; another option gets "`no_redirects(...)` is not a scope option that takes a value"
and a hint naming the valid forms. Pinned in `name_scope_invalid`.
