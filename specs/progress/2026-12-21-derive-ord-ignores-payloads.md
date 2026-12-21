`[P1]` `derive Ord` on a variant ignores constructor payloads (2026-12-21)

Wrong results, interpreted and compiled. `derive Ord for T` on a variant type
compares only the constructor's declaration index and returns the index
difference, so two values of one constructor always compare equal:

```march
mod Main do
  needs IO.Console
  type B = B(Int, Int)
  derive Eq, Ord for B
  fn main() needs IO.Console do
    println(int_to_string(compare(B(2, 6), B(1, 5))))   -- prints 0, should be 1
    println(int_to_string(compare(B(1, 5), B(1, 6))))   -- prints 0, should be -1
  end
end
```

Derived `Eq` does look at payloads, so `compare(a, b) == 0` while `a != b`,
which breaks the `Ord` laws; `List.sort_by(xs, fn (a, b) -> a < b)` leaves
same-constructor values in input order. The index difference also means
`compare` can return -2, 3, ... where the built-in `compare` and record derive
return -1/0/1.

Cause: `lib/desugar/desugar_derive.ml`, the `"Ord"` arm, `TDVariant` case:
it matches each side against wildcard patterns and returns
`_oi_a - _oi_b`. The record case already compares field by field.
`specs/lang/surface-syntax.md` documented the payload-ignoring behaviour as
intentional; that section needs rewriting with the fix.

Done when: different constructors order by declaration index (-1 / 1); the
same constructor compares its payload fields left to right, each by its own
`Ord`, first non-zero wins; interpreted, `--compile`, `--target js` and the
REPL JIT agree.

## Fixed (2026-12-21)

`lib/desugar/desugar_derive.ml`, `"Ord"` arm. The variant case now generates

```
match (a, b) do
  (C(_oa0, ..), C(_ob0, ..)) -> lexicographic Ord.compare over the payloads
  ...
  _ -> if ctor_index(a) < ctor_index(b) then -1 else 1
end
```

with the mixed-constructor arm left out for a single-constructor type (it
would be unreachable). The payload chain is lazy: a later field is compared
only when every earlier one tied (`let _ocN = Ord.compare(..); if _ocN != 0
then _ocN else ...`). The record case uses the same chain, so it is now lazy
too; its results are unchanged. Payloads are compared with `Ord.compare`, so a
nested derive-Ord type, a generic parameter, String and Float all use their
own impls. `interface_laws.ml` and `desugar_migrate_derive.ml` have no Ord
code of their own.

Tests: `test/native/derive_ord_payloads.march` (compiled and `--target js`
goldens, both matching the interpreter and `--jit`): two-field ctor, nullary
ctors mixed with payload ones, String and Float payloads, a derive-Ord type
inside another's payload, a recursive tree, a generic `P(a)`, newtypes, a
record holding a derived variant, and `List.sort_by` with `<`.
`test/stdlib/test_derive_ord.march` (registered in `test_stdlib_march`):
`Check.all` properties that derived `compare` agrees with a hand-written
lexicographic compare, is antisymmetric, is zero exactly when `==` holds, and
that `List.sort_by` with `<` sorts; also passes compiled (`--compile --test`)
and under `--target js --test`. Both fail on the old derive. The REPL JIT was
checked with `:load` of a module deriving Ord.

Goldens that pinned the old result were updated: `test/native/adt_ord_operators`
(`Wrap(1) < Wrap(2)` and `Pair(1,1) < Pair(1,2)` are now true) and three
`newtype_derived_method_crash` cases in `test/test_codegen.ml`.
`specs/lang/surface-syntax.md`'s "Derived Ord/Hash ignore constructor
payloads" section, which called the old behaviour intentional, is rewritten.
Derived `Hash` on a variant still hashes the constructor index only (lawful,
unchanged).
