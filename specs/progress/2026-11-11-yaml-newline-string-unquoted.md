`[P2]` Yaml.to_string emits a string containing a newline unquoted, corrupting the document (2026-11-11)

`needs_quoting` does not look for `\n`, so a string with a newline and no other special character is written raw across two lines. `Yaml.parse` then reads the second line as a new key, or merges it with the next key. `yaml_str_escape` already knows how to write `\n`; it is just never reached.

Found by the 2026-10-18 doc sweep; re-verified 2026-11-11 on a7110f95f.

Repro:

```march
mod A do
needs IO.Console
fn main(_c : Cap(IO.Console)) do
  let v = Yaml.YMap([("k", Yaml.YStr("line1\nline2")), ("z", Yaml.YInt(1))])
  let out = Yaml.to_string(v)
  println(out)
  println("--")
  println(to_string(Yaml.parse(out)))
  let v2 = Yaml.YMap([("k", Yaml.YStr("a\nb: 2"))])
  println(to_string(Yaml.parse(Yaml.to_string(v2))))
  let v3 = Yaml.YMap([("k", Yaml.YStr("a\nb"))])
  println(to_string(Yaml.parse(Yaml.to_string(v3))))
end
end
```

Expected: `k: "a\nb"` and `Ok(YMap([("k", YStr("a\nb"))]))`

Actual (interpreted / compiled): `Ok(YMap([("k", YStr("a")), ("b", YNull)]))` / same

Source: `needs_quoting` in stdlib/yaml.march.

Update 2026-11-22 (`40f901bab`): still reproduces for `v` and `v3` above (`"line1\nline2"` merges with the next key; `"a\nb"` comes back as `k: a` plus a key `b` with `YNull`). `v2` (`"a\nb: 2"`) now round-trips, because the `: ` already forces quoting; a newline with no other special character is still written raw.

## Fixed 2026-12-12

Fixed 2026-12-12 with the other three Yaml serializer todos by replacing the emitter (`value_to_yaml`) with
`yaml_inline` / `yaml_block`: a nested sequence or map always goes one level under its key or dash, a map
inside a sequence starts on the dash's line, and the top level has no leading newline. `needs_quoting` now
asks `coerce_scalar` whether a bare string would come back as a string (so every spelling the parser knows is
quoted), and also quotes a newline, CR, tab, a leading indicator (`-`, `?`, `'`, `&`, `*`, `!`, `|`, `>`,
`%`, `@`, backtick, space) or a trailing space; `yaml_str_escape` gained `\r`. Tests: `test/stdlib/test_serializer_escaping.march`, "Yaml.to_string
round trips". Not fixed: a map key that needs quotes still does not round trip, because `Yaml.parse` does not
read quoted block-map keys (`specs/todos/2026-12-12-yaml-parse-quoted-block-keys.md`).
