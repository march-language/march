# `[P1]` `Toml.parse` rejects a key line with a trailing comment unless a blank line follows (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```
Toml.parse("a = 1 # c\nb = 2")     -- Err(TomlError("unexpected 'b' after value", 2, 0))
Toml.parse("a = 1 # c\n[t]\nx = 1") -- Err(... "unexpected '[' after value" ...)
Toml.parse("a = 1 # c\n\nb = 2")   -- Ok
```

Cause: `skip_ws_inline` (`stdlib/toml.march:183-188`) calls `skip_line` on `#`, which also
consumes the newline; `parse_document` then expects a newline or end of input and finds the
first byte of the next line. The comment skip should stop before the newline.
