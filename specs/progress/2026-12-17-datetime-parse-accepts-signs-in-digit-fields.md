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

## Fixed (2026-12-19)

`parse_digits` checks that each of its `n` bytes is 48-57 before calling `string_to_int`,
so the fix does not depend on the `string_to_int` grammar (Task 2 of the fuzz plan).
`parse` and `parse_offset` (date, time and offset fields) both use it. Tests in
`test/stdlib/test_datetime.march` ("digit fields"): every input in this todo, including
the compiled-only `" 024- 1- 5"` and interpreter-only `"2_24-01-15"` and `"0x10-01-15"`,
is an `Err` naming the field; `parse_offset("2024-01-15T+1:-0:+5++1:+5")` and signed
offset digits are `Err`; plain digits such as `0999-01-15 09:08:07` still parse.
