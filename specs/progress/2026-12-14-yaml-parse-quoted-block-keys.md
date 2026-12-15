`[P3]` `Yaml.parse` does not read a quoted block-map key (2026-12-12)

`Yaml.to_string` quotes a map key the same way it quotes a value, so a key such as `true`, `12`,
`a: b` or one holding a newline is written as `"true": 1`. `Yaml.parse` does not accept that: a line
starting with `"` or `'` is read as a quoted scalar, so

```march
Yaml.parse(Yaml.to_string(Yaml.YMap([("true", Yaml.YInt(1))])))
```

returns `Ok(YStr("true"))`, and the rest of the document is lost. Keys that need no quotes round-trip.

Where: `parse_block` (the `34`/`39` arms read the scalar and stop), `peek_key_colon` (does not skip a
quoted key), `collect_key` (stops at the first `:` even inside quotes), and the inline-item mapping
check in `parse_block_seq`. Each needs to read a quoted key and then require `:` plus whitespace.

Found while fixing the Yaml serializer todos (`specs/progress/2026-11-11-yaml-*.md`); the
round-trip test in `test/stdlib/test_serializer_escaping.march` leaves quoted keys out until this
is fixed.


## Fixed (2026-12-14)

`stdlib/yaml.march`: `quoted_key_colon_at` checks for a quoted scalar on one line followed by `:`
and whitespace. `peek_key_colon` uses it when the line starts with a quote, so `parse_block` (its
`34`/`39` arms) and the inline-item check in `parse_block_seq` open a mapping. The new
`read_block_key` reads the key with `scan_dq_body` / `scan_sq_body` in `parse_block_map`. A quoted
empty key (`"": 1`) is kept, not skipped. A quoted scalar with no colon after it is still a
scalar. Tests in `test/stdlib/test_serializer_escaping.march`: "keys that need quotes round trip"
(fails on the old code) and "hand-written quoted keys".
