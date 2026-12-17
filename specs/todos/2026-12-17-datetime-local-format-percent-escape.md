# `[P3]` `DateTime.local_format` expands `%z` after a `%%` escape (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

`DateTime.format(dt, "%%Y %%z %%Z")` gives `"%Y %z %Z"`, but
`DateTime.local_format(l, "%%Y %%z %%Z %%:z")` gives `"%Y -0800 PST -08:00"`.

Cause: `stdlib/datetime.march:783-785` runs `string_replace_all` for `%:z` / `%z` / `%Z` on
the output of `format`, after `%%` has already become `%`. Substitute the zone directives
before (or inside) the single formatting pass.
