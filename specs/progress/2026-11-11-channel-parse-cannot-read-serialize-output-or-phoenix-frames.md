`[P2]` Channel.parse does not round-trip Channel.serialize and rejects ordinary Phoenix frames (2026-11-11)

`Channel.parse` extracts fields by substring search. A string field ends at the first `"`, so a field containing a quote (which `serialize` escapes as `\"`) is cut at the backslash and `parse(serialize(m))` is not `m`. A `null` field (Phoenix clients send `"join_ref":null` on heartbeats) or a space after a colon gives `None`. The doc string lists the null and spacing limits, but the escaped-quote case contradicts its claim that it accepts what `serialize` produces.

Repro:
```march
mod A do
needs IO.Console
fn main(_c : Cap(IO.Console)) do
  let cm = Channel.make_msg("0", "1", "room:\"x\"", "new_msg", "{}")
  let wire = Channel.serialize(cm)
  println(wire)
  println(to_string(Channel.parse(wire)))
end
end
```
```march
mod A do
needs IO.Console
fn main(_c : Cap(IO.Console)) do
  -- Phoenix clients send join_ref:null for pushes outside a join and for heartbeats.
  let s = "{\"join_ref\":null,\"ref\":\"1\",\"topic\":\"phoenix\",\"event\":\"heartbeat\",\"payload\":{}}"
  println(to_string(Channel.parse(s)))
end
end
```
```march
mod A do
needs IO.Console
fn main(_c : Cap(IO.Console)) do
  -- Valid JSON with a space after each colon (what JSON.stringify(x, null, 1) or many encoders emit).
  let s = "{\"join_ref\": \"0\", \"ref\": \"1\", \"topic\": \"room:lobby\", \"event\": \"new_msg\", \"payload\": {}}"
  println(to_string(Channel.parse(s)))
end
end
```

Expected: topic `room:"x"` survives the round trip; the null and spaced frames parse.

Actual (interpreted / compiled): topic comes back as `room:\`; the other two give `None` (interpreted).

Source: `parse`, `extract_json_string` in `stdlib/channel.march`. Using the JSON module would fix all three.

Found by the 2026-10-18 doc sweep; re-verified 2026-11-11 on a7110f95f.

## Fixed 2026-12-13

`Channel.parse` now reads the frame with the `Json` parser instead of searching for
substrings. Escapes are decoded, so `parse(serialize(m))` is `Some(m)`; fields may come in
any order with any JSON whitespace; `join_ref` and `ref` accept `null` (read as `""`, since
`ChannelMsg` keeps them as `String`). `topic` and `event` must be strings, and a frame that
is not a JSON object with all five fields gives `None`.

The payload is still kept as the text it was written with. `Json.parse` alone cannot give
that back (re-encoding a parsed value changes number spellings such as `1.50` and loses
precision on integers above 2^53), so the fix adds `Json.parse_members`: it parses a JSON
object and returns each member as `(key, value, raw)`, where `raw` is the value's source
text. It shares `parse_value` with `Json.parse`, so both accept exactly the same JSON.

Tests: `describe "Channel.parse"` in `test/stdlib/test_channel.march` (escaped fields,
`null` join_ref, whitespace and field order, wrong type and missing field),
`describe "Json.parse_members"` in `test/stdlib/test_json.march`, and the doc examples of
both functions (`scripts/check-stdlib-doctests.py`). The three repros above were run
interpreted and compiled.
