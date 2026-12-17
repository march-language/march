# `[P1]` `Decimal.parse` returns `Some(0)` for a valid decimal that overflows (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```
Decimal.parse("4611686018427387904")        -- Some(0)
Decimal.parse("-99999999999999999999.99")   -- Some(0.00)
Decimal.parse("0.12345678901234567890")     -- Some(0.00000000000000000000)
```

The doc says `parse` exists to return `None` "instead of a silent zero".

Cause: `parse` (`stdlib/decimal.march:162-186`) checks the shape and then calls `from_string`,
whose `string_to_int ... None -> 0` fallback swallows the overflow. `parse` should fail when
either half does not fit.
