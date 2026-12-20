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

## Fixed (2026-12-20)

New warning `self_recursive_impl` (category RECURSION, `Typecheck.warn_self_recursive_impl`,
called on every `DImpl`): an `impl Eq(T)` whose `eq` is a single clause whose whole body is
`p1 == p2`, `p1 != p2`, `eq(p1, p2)` or `Eq.eq(p1, p2)` on its own two parameters (either
order), or an `impl Ord(T)` whose `compare` is `compare(p1, p2)` or `Ord.compare(p1, p2)`.
"This `eq` calls itself and never returns: `a == b` on this type runs this impl's `eq`
again." with "Compare the fields instead, or use `derive Eq`." It does not fire on a
primitive (`impl Eq(Int) do fn eq(a, b) do a == b end end`, where `==` is the builtin), nor
on a body that does anything else (a `match` on the fields).

`--explain` page: specs/lang/errors/self_recursive_impl.md (and its generated
docs/errors/ page).

Tests: test/errors/self_recursive_impl_1 (`a == b`, the page's program) and
self_recursive_impl_2 (the witness idiom `eq(x, y)`), and test_compiler "self-recursive impl
Eq / Ord warned" (both spellings and an Ord one warned; a field-comparing impl and
`impl Eq(Int)` not). `specs/lang/types/accept/t88_impl_distinct_modules.march` and the
typecheck-only test in test/test_compiler.ml still use the witness idiom; they assert no
errors and now also carry this warning.
