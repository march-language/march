# `[P2]` `Xml.to_string` overflows the stack on a document `Xml.parse` accepted (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

5000 nested `<a>` elements parse, then compiled `Xml.to_string` dies with
`fatal SIGBUS ... fault in its stack guard page (overflow)`. Compiled only at this depth; the
interpreter survives it.

`Json`, `Toml` and `Yaml` cap nesting at 512; `Xml.parse` has no limit, and `node_to_string`
/ `node_to_string_pretty` (`stdlib/xml.march`) recurse per level. Add the same depth limit to
`Xml.parse` (an attacker-controlled document should not be able to crash the process).

## Fixed (2026-12-19)

`Xml.parse` counts open elements and refuses the 513th level with `nesting deeper than 512
levels`, the same limit and wording as `Json`, at the `<` of the tag that would open it
(self-closing included). `to_string` stays recursive.

At `--opt 0` a 512-level document still overflowed the stack in `to_string_pretty`, which
recursed through `List.map` and `List.filter`. Its children are now built by a tail-recursive
`pretty_kids` loop, so each level costs two frames; compiled at `--opt 0` and `--opt 2`, a
512-level document now prints with `to_string` and `to_string_pretty`, and 5000 levels is a
parse error at 1:1536.

Tests: `test/stdlib/test_xml.march`, describe "Nesting limit" (512 round-trips, 513 and an
unclosed 20000-level document are errors).
