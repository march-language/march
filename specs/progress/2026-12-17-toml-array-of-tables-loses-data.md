# `[P1]` `Toml.parse` silently loses data with nested arrays of tables (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```
Toml.parse("[[a]]\nn = 1\n[[a.b]]\nx = 1\n[[a]]\nn = 2\n[[a.b]]\nx = 2")
-- Ok(TTable([("a", TTable([("b", TArray([TTable([("x", TInt(2))])]))]))]))
```

The array `a`, `n = 1`, `n = 2` and `x = 1` are gone. Also:

- `[[a]]\nx = 1\n[a.b]\ny = 2` (valid TOML 1.0) is `Err("type conflict at table header: a.b")`.
- `[a]\nx = 1\n[[a]]\ny = 2` (invalid) is `Ok`, with table `a` and `x = 1` replaced by an array.

Cause: `append_aot` (`stdlib/toml.march:899-917`) has `_ -> Nil` arms that discard an existing
`TArray` or `TTable`, and `ensure_table_at_path` (`toml.march:880-887`) treats an array of
tables as a conflict where it should descend into the array's last element.

## Fixed (2026-12-19)

A new helper, `descend_aot` in `stdlib/toml.march`, steps into the value an intermediate key
names: a table gives its own pairs, and an array whose last element is a table gives that
element's pairs, with a `rebuild` closure that puts changed pairs back in place. `step_into`
wraps it (an absent key becomes an empty table, anything else is the conflict marker), and
`ensure_table_at_path` (`[a.b]`), `append_aot` (`[[a.b]]`) and `set_nested` (`k = v`) all step
through intermediate keys with it. `append_aot` no longer discards an existing value: its last
key must be absent or an array whose elements are all tables, else it returns the conflict
marker, which `parse_document` now checks. So the nested input keeps both elements of `a`,
`[[a]]` then `[a.b]` parses, and `[a]` then `[[a]]`, `a = 1` then `[[a]]`, `a = [1]` then
`[[a]]` and `[[a]]`, `b = 1`, `[[a.b]]` are errors. `[[a]]` after an inline array of tables
stays accepted, as the value tree cannot tell the two apart.

`get_at_path` and `update_last_aot` had no callers, so they were deleted rather than changed.

Tests: six new cases in the "Array of tables" group in `test/stdlib/test_toml.march`, including
the TOML spec's fruit/varieties example.
