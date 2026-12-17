# `[P2]` `Decimal` panics at scale 16 to 18 though the result fits (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```march
Decimal.add(Decimal.from_int(1), Decimal.from_string("0.0000000000000001"))
```

panics with "attempt to multiply with overflow" (`stdlib/decimal.march:48`); the expected
value is `1.0000000000000001`. Also `Decimal.div(1, 3, 16)`, `div_round(1, 3, 15)`,
`round(0.1234567890123456, 0)` and `compare(1, 1e-16)`. Scale 15 works.

Cause: `pow10` (`stdlib/decimal.march:46-57`) squares the base once more on its last
iteration (`go(b * b, e / 2, acc * b)`), so for n = 16..18 it computes 10^32 on the way to a
result that fits. Stop squaring when the remaining exponent is 1.
