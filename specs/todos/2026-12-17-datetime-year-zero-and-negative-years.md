# `[P2]` `DateTime` is inconsistent for years <= 0 (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

`DateTime.parse("0000-02-29")` succeeds, so these values are reachable.

- `diff_seconds(0001-01-01, 0000-12-31)` is 0 (expected 86400) and `compare` is 0.
- `to_timestamp(from_timestamp(-62135596801))` is -62135510401.
- `add_days(add_days(0001-01-01, -1), 1)` is 0001-01-02.
- `day_of_week(0000-12-31)` equals `day_of_week(0001-01-01)`.
- `format` of year -1 gives `"00-1-12-31"`.

Cause: `year_to_days` (`stdlib/datetime.march:65`) counts leap days only for `y1 > 0`, while
`days_to_date` walks years with `is_leap`, which treats year 0 as a leap year; `pad_int`
zero-pads a negative number. Either make the proleptic calendar consistent or reject years
below 1 in `parse` and the constructors. Years 1 to 9999 round-trip (4000-run property).
