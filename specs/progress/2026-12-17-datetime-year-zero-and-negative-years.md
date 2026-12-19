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

## Fixed (2026-12-19)

The calendar is now proleptic for every year instead of rejecting years below 1.
`leap_count` uses `int_div_floor`, so `leap_count(n) - leap_count(n - 1)` is 1 exactly when
`is_leap(n)`, for negative `n` too, and `year_to_days` calls it for every year (it used to
count leap days only above year 1). Year 0 has 366 days, as `is_leap(0)` says. `pad_int`
writes the sign before the padded digits: year -1 formats as `-0001`. Tests in
`test/stdlib/test_datetime.march` ("years below 1"): `diff_seconds(0001-01-01,
0000-12-31)` is 86400 and `compare` is 1; `add_days` crosses into year 0 and back;
`to_timestamp(from_timestamp(t)) == t` for -62135596801, -62167219201 and 0; 0000-02-29
parses and is followed by 0000-03-01; `day_of_week(0000-12-31)` is 0 (Sunday) after
Monday 0001-01-01; `format` of year -1. All failed before the fix; all pass interpreted
and compiled.
