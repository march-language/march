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
