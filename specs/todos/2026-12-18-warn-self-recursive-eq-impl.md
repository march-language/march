# `[P3]` Warn on an `impl Eq` whose `eq` only calls `==`/`eq` on its own two parameters (2026-12-18)

Filed from the final review of the 2026-12-17 stdlib-fuzz PR 2 (compiled `==` dispatch).

Since PR 2, compiled and JS `==` on a type with a hand-written `impl Eq` call that impl.
An impl that is really a self-call now loops forever at 100% CPU on every backend (the
interpreter always did), with no diagnostic:

```march
type W = W(Int)
impl Eq(W) do
  fn eq(a, b) do a == b end      -- spelling 1
end
-- or: fn eq(x, y) do eq(x, y) end   -- spelling 2 (the old "coherence witness" idiom)
fn main() do println(to_string(W(1) == W(1))) end   -- hangs
```

Before PR 2 such a program compiled and ran structurally, so code that copied the
witness idiom goes from working to hanging. The repo's own `adt_eq_native` fixture had it
(converted to `derive Eq` in the PR 2 fix wave); `specs/lang/types/accept/t88_impl_distinct_modules.march`
and `test/test_compiler.ml` still use it in typecheck-only tests.

**Suggested fix:** in the typechecker, when checking an `impl Eq(T)` (and likewise
`Ord.compare`), warn if the method body is exactly `p1 == p2`, `p1 != p2`, `eq(p1, p2)`
or `Eq.eq(p1, p2)` (either order) where `p1`, `p2` are its own two parameters: "this
`eq` calls itself and never returns; compare the fields or use `derive Eq`". Add an
`test/errors/` case for both spellings.
