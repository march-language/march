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
