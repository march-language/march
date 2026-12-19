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

## Fixed (2026-12-18)

`skip_ws_inline` now skips a trailing comment with a new `skip_comment`, which stops at the
LF (or the CR of a CRLF) or the end of input instead of consuming the line break, so
`parse_document` sees the newline it expects. `parse_document`'s own `#` branch still uses
`skip_line`, which passes the newline, as it should. Tests in `test/stdlib/test_toml.march`
("Multiple keys" group): the three inputs above, `a = 1 # c\r\nb = 2`, a comment ending the
file, and comments inside a multi-line array.
