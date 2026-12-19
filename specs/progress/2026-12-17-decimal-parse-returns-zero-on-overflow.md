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

## Fixed (2026-12-18)

New `pfn parse_coefficient(s) : Option((Int, Int))` (with `pfn digits_and_scale`) splits the
text at its first `.` and reads the digits with `string_to_int`, returning `None` when they do
not form an Int. `parse` calls it on the signed text (so `-4611686018427387904` fits) and
returns `None` on overflow; `from_string` calls it too and keeps its documented zero, at the
text's scale, for unparsable or overflowing input (doc updated). This relies only on
`string_to_int` returning `None` on overflow, true on main for the interpreter and native;
the JS backend's narrower safe-integer range makes `parse` `None` sooner there. Tests in
`test/stdlib/test_decimal.march`: the three todo inputs and `-4611686018427387905` are `None`;
`4611686018427387903`, `-4611686018427387904`, `+4611686018427387903` and
`461168601842738790.3` round-trip.
