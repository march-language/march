# `[P2]` `DateTime.parse` accepts signs and whitespace inside its digit fields (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

The doc promises fixed `YYYY-MM-DD` digit fields. All of these are `Ok`:

```
DateTime.parse("+024-01-15")              -- year 24
DateTime.parse("-024-01-15")              -- year -24
DateTime.parse("2024-+1-+5")
DateTime.parse("2024-01-15 +1:-0:+5")
DateTime.parse_offset("2024-01-15T+1:-0:+5++1:+5")
```

Compiled only: `" 024- 1- 5"`. Interpreter only: `"2_24-01-15"` (year 224), `"0x10-01-15"`
(year 16); see the `string_to_int` grammar todo.

Cause: `parse_digits` (`stdlib/datetime.march:114-126`) hands the slice to `string_to_int`
without checking that every byte is a digit.
