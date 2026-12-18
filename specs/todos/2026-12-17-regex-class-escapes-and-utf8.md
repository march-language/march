# `[P2]` `Regex`: `\d`, `\s`, `\w` inside `[...]` are literal letters; matching splits UTF-8 (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```
Regex.find("[\\d.]+", "v1.25b")    -- Some("."),  expected Some("1.25")
Regex.find("[\\d]+", "abd12")      -- Some("d"),  expected Some("12")
Regex.find("[^\\s]+", "sass y")    -- Some("a"),  expected Some("sass")
```

Both engines. Cause: `parse_class_body` (`stdlib/regex.march:611-621`) maps `\x` to the
literal byte `x` for everything but `\n`, `\r`, `\t`.

Byte-oriented matching also splits characters, though the module doc calls `.` "any single
character": `Regex.find("é+", "ééé")` is `Some("é")`, `Regex.find_all(".", "é")` returns two
invalid one-byte strings, and `Regex.replace_all("[^a]", "_", "aéa")` is `"a__a"`.
`Regex.matches("a$b", "a$b")` is false while `Regex.matches("a^b", "a^b")` is true.
