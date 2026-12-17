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
