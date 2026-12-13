`[P2]` Yaml.to_string leaves Yes/True/No/NULL unquoted, so strings come back as booleans or null (2026-11-11)

`needs_quoting` compares against lowercase spellings only (`true`, `false`, `null`, `yes`, `no`, `on`, `off`). `Yaml.parse` recognises other capitalisations (`Yes`, `True`, `No`, `FALSE`, `NULL`, `Null`), so a `YStr` with one of those values changes type on a round trip.

Found by the 2026-10-18 doc sweep; re-verified 2026-11-11 on a7110f95f.

Repro:

```march
mod A do
needs IO.Console
fn main(_c : Cap(IO.Console)) do
  fn rt(s) do
    let v = Yaml.YMap([("k", Yaml.YStr(s))])
    let out = Yaml.to_string(v)
    println(out ++ "  =>  " ++ to_string(Yaml.parse(out)))
  end
  rt("Yes")
  rt("True")
  rt("No")
  rt("NULL")
  rt("On")
  rt("yes")
  rt("Null")
  rt("FALSE")
  rt("Off")
end
end
```

Expected: `k: "Yes"` and `Ok(YMap([("k", YStr("Yes"))]))`

Actual (interpreted / compiled): `k: Yes  =>  Ok(YMap([("k", YBool(true))]))` / same

Source: `needs_quoting` in stdlib/yaml.march.

## Fixed 2026-12-12

Fixed 2026-12-12 with the other three Yaml serializer todos by replacing the emitter (`value_to_yaml`) with
`yaml_inline` / `yaml_block`: a nested sequence or map always goes one level under its key or dash, a map
inside a sequence starts on the dash's line, and the top level has no leading newline. `needs_quoting` now
asks `coerce_scalar` whether a bare string would come back as a string (so every spelling the parser knows is
quoted), and also quotes a newline, CR, tab, a leading indicator (`-`, `?`, `'`, `&`, `*`, `!`, `|`, `>`,
`%`, `@`, backtick, space) or a trailing space; `yaml_str_escape` gained `\r`. Tests: `test/stdlib/test_serializer_escaping.march`, "Yaml.to_string
round trips". Not fixed: a map key that needs quotes still does not round trip, because `Yaml.parse` does not
read quoted block-map keys (`specs/todos/2026-12-12-yaml-parse-quoted-block-keys.md`).
