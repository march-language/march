# `[P3]` `==` and `<` on a tuple of 6+ components ignore the components' own `Eq`/`Ord` impls (2026-12-18)

Filed from the final review of the 2026-12-17 stdlib-fuzz PR 2 (compiled `==` dispatch).

The prelude carries `impl Eq((a, b))` .. `impl Eq((a, b, c, d, e))` and the matching
`impl Ord` instances (`stdlib/prelude.march`, the tuple `Ord` block near line 427 and the
tuple `Eq` block near line 492), and nothing wider: no impl can be written once for
every arity. So a tuple of 6 or more components compares structurally, ignoring a
component's hand-written impl.

Repro (consistent on every backend since PR 2's fix wave; the interpreter's `eq_value`
in `lib/eval/eval_runtime.ml` was capped at arity 5 to match compiled and JS):

```march
type Frac = Frac(Int, Int)
impl Eq(Frac) do
  fn eq(a, b) do
    match (a, b) do (Frac(n1, d1), Frac(n2, d2)) -> n1 * d2 == n2 * d1 end
  end
end
-- true:  (Frac(1, 2), 1) == (Frac(2, 4), 1)
-- false: (Frac(1, 2), 1, 2, 3, 4, 5) == (Frac(2, 4), 1, 2, 3, 4, 5)
```

`test/native/user_eq_dispatch.march` pins the current `false`. `<` on a 6-tuple is
likely split the same way: the interpreter's `tuple_compare` (`eval_runtime.ml`) walks
any arity, while compiled code has no `Ord` impl past 5; check and pin it.

**Cause:** `Mono.needs_eq_dispatch` (`lib/tir/mono.ml`, the `Tir.TTuple` arm) routes a
tuple only if `$TupleN` has an impl; the prelude stops at 5.

**Suggested fix:** either generate the tuple `Eq`/`Ord` impls up to a larger arity
(e.g. 8 or 12, as other ML stdlibs do), or teach the emitter's structural tuple compare
to call a component's impl when `needs_eq_dispatch` says the component needs one, which
covers every arity. Then lift the arity cap in `eq_value` and update the fixture line.

## Fixed (2026-12-20)

Took the first suggested fix: stdlib/prelude.march now has `impl Eq` and `impl Ord` for
tuples of 2 to 12 components (Rust's limit; generated in the same shape as the 2- to 5-ary
impls). The interpreter's `eq_value` compares 2- to 12-tuples componentwise, and
`Mono.needs_eq_dispatch` finds the impls by arity as before, so the three backends agree.

Before, a 6-tuple was not `Ord` at all (`<` on one was a `missing_impl` error on every
backend), and `==` on one ignored a component's hand-written `Eq`. A tuple of 13 or more
components still compares structurally with `==` on every backend and is still not `Ord`;
specs/lang/interfaces.md says so. The emitter-side alternative (a structural tuple compare
that calls a component's impl) would cover every arity but needs the same change in the
LLVM `==` helper, the JS runtime's `march_deep_eq` and the interpreter; not done.

Tests: test/native/tuple_wide_ord (`==`, `<`, `<=`, `>`, `>=`, `compare` and a sort on 6-,
8- and 12-tuples with a `Frac` component whose Eq/Ord compare by value; compiled,
interpreted and `--target js` against one `.expected`; it did not typecheck before) and
test/native/user_eq_dispatch (the 6-tuple line is now `true`, plus a 12-tuple `true` and a
13-tuple `false`).

Not changed: the tuple `Show` and `Hash` impls still stop at 5 components.
