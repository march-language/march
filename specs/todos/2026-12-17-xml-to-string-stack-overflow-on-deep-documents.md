# `[P2]` `Xml.to_string` overflows the stack on a document `Xml.parse` accepted (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

5000 nested `<a>` elements parse, then compiled `Xml.to_string` dies with
`fatal SIGBUS ... fault in its stack guard page (overflow)`. Compiled only at this depth; the
interpreter survives it.

`Json`, `Toml` and `Yaml` cap nesting at 512; `Xml.parse` has no limit, and `node_to_string`
/ `node_to_string_pretty` (`stdlib/xml.march`) recurse per level. Add the same depth limit to
`Xml.parse` (an attacker-controlled document should not be able to crash the process).
