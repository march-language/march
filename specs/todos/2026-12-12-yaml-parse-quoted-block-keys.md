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
