`[P2]` Yaml.to_string misindents a map inside a sequence; the round trip loses data (2026-11-11)

A `YMap` inside a `YSeq` is emitted with its first key after `- ` plus the nested pad, and the remaining keys at a different column. `Yaml.parse` reads back only the first key of the first element and drops the rest, returning `Ok`. A top-level sequence also starts with a stray newline.

Found by the 2026-10-18 doc sweep; re-verified 2026-11-11 on a7110f95f.

Repro:

```march
mod A do
needs IO.Console
fn main(_c : Cap(IO.Console)) do
  let v = Yaml.YSeq([Yaml.YMap([("a", Yaml.YInt(1)), ("b", Yaml.YInt(2))]), Yaml.YMap([("c", Yaml.YInt(3))])])
  let out = Yaml.to_string(v)
  println(out)
  println("--")
  println(to_string(Yaml.parse(out)))
end
end
```

Expected: `Ok(YSeq([YMap([("a", YInt(1)), ("b", YInt(2))]), YMap([("c", YInt(3))])]))`

Actual (interpreted / compiled): `Ok(YSeq([YMap([("a", YInt(1))])]))` / same

Source: `value_to_yaml` (YSeq arm) in stdlib/yaml.march.

## Fixed 2026-12-12

Fixed 2026-12-12 with the other three Yaml serializer todos by replacing the emitter (`value_to_yaml`) with
`yaml_inline` / `yaml_block`: a nested sequence or map always goes one level under its key or dash, a map
inside a sequence starts on the dash's line, and the top level has no leading newline. `needs_quoting` now
asks `coerce_scalar` whether a bare string would come back as a string (so every spelling the parser knows is
quoted), and also quotes a newline, CR, tab, a leading indicator (`-`, `?`, `'`, `&`, `*`, `!`, `|`, `>`,
`%`, `@`, backtick, space) or a trailing space; `yaml_str_escape` gained `\r`. Tests: `test/stdlib/test_serializer_escaping.march`, "Yaml.to_string
round trips". Not fixed: a map key that needs quotes still does not round trip, because `Yaml.parse` does not
read quoted block-map keys (`specs/todos/2026-12-12-yaml-parse-quoted-block-keys.md`).
