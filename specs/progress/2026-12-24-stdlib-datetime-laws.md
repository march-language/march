# DateTime: proved calendar arithmetic

**Done:** 2026-12-24.

`stdlib/datetime.march` had no lemma of its own. Its calendar core is now proved, 35 lemmas, all
in `stdlib/lemmas.verified`.

## Refactor (behaviour kept)

The loops were helpers nested in `date_to_days` and `days_to_date`. They are now private
top-level functions so a lemma can name them: `month_sum`, `find_year_fwd`, `find_year_bwd`,
`find_month`, plus `year_len`, `year_of_days`, `day_secs`, `day_index`, `weekday`.

- `is_leap`, `from_timestamp` and `day_of_week` use `%` and `/` where they used `int_mod` and
  `int_div`. The two pairs are the same operation at run time; only the operators are in the
  logic.
- `find_year_bwd` counts a positive `need` where it carried a negative remainder. The year and
  the day of the year it returns are the same.

Checked: 123 timestamps from year 1 to 2100 (leap days, century years, both sides of 1970) agree
with Python's `datetime` for the date, the time, the weekday and the round trip, in the
interpreter and in an `--opt 2` binary, and the two outputs are byte-identical.
`test/stdlib/test_datetime.march` passes (2572 tests).

## What is proved

- `leap_count_step`: the closed form `n/4 - n/100 + n/400` (floor division) grows by one exactly
  at a leap year, for negative years too. `year_step` follows.
- `find_year_fwd_keeps`, `find_year_bwd_keeps`, `find_month_keeps`: each search keeps the day
  number and ends inside the year or month it returns.
- `months_fill_year`: the twelve months add up to 365 or 366.
- `days_round_trip`: `date_to_days(days_to_date(d)) == d` for every `Int`.
- `days_to_date_valid`: the month is 1 to 12 and the day exists in that month.
- Public laws: `timestamp_round_trip`, `from_timestamp_date_valid`, `from_timestamp_time_valid`,
  `add_seconds_exact`, `add_days_exact`, `diff_after_add`, `compare_antisymmetric`,
  `day_of_week_range`.

No function or lemma carries `@[decreases]`: the metrics are found by the checker
(`specs/progress/2026-12-24-refine-loop-reflection.md`).

## Tests

`test/test_refine_stdlib_list.ml`: five mutants (a leap rule that keeps centuries, a month search
that counts days from 0, a backward year search off by one, minutes taken from the whole day, a
truncating day split) each break their lemma; 18 lemmas are checked as admitted from the manifest.

## Not proved

- `day_of_week(add_days(dt, 1)) == (day_of_week(dt) + 1) % 7` is skipped as `reflect-fuel`. The
  private steps `weekday_next` and `weekday_week` are proved.
- The other direction of the round trip, `from_timestamp(to_timestamp(dt)) == dt` for a valid
  `dt`, needs "valid date" as a predicate and uniqueness of the search result.
- `format` and `parse` work on strings, whose contents are not in the logic.
