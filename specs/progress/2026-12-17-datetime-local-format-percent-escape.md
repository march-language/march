# `[P3]` `DateTime.local_format` expands `%z` after a `%%` escape (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

`DateTime.format(dt, "%%Y %%z %%Z")` gives `"%Y %z %Z"`, but
`DateTime.local_format(l, "%%Y %%z %%Z %%:z")` gives `"%Y -0800 PST -08:00"`.

Cause: `stdlib/datetime.march:783-785` runs `string_replace_all` for `%:z` / `%z` / `%Z` on
the output of `format`, after `%%` has already become `%`. Substitute the zone directives
before (or inside) the single formatting pass.

## Fixed (2026-12-19)

`format` is now a thin wrapper over a private `format_with(dt, fmt, zone)`. With
`zone = Some(tz)` (from `local_format`) the one left-to-right scan also expands `%:z`, `%z`
and `%Z`; with `None` (from `format`) they are copied through as before. The `%z` text
moved to a private `compact_offset`. Tests in `test/stdlib/test_datetime.march`
("local_format escapes"): in PST, `"%%Y %%z %%Z %%:z"` formats as `"%Y %z %Z %:z"`,
`"%z %Z %:z"` as `"-0800 PST -08:00"`, and `format` still leaves zone directives alone.
`local_format`'s doc gained a `%%z` doctest.
