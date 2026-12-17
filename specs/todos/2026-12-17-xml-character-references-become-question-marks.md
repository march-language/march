# `[P2]` `Xml.parse` turns numeric character references into `?` (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```
Xml.parse("<a>&#65;&#x42;</a>")       -- Text("??"), expected "AB"
Xml.parse("<a t=\"it&#39;s\"/>")      -- ("t", "it?s")
Xml.parse("<a>&nbsp;</a>")            -- Text("?")
Xml.parse("<a>&lambda;</a>")          -- Err("unknown entity")
```

The doc says "Entity references are decoded". `parse_entity_at` (`stdlib/xml.march:289-301`)
is a placeholder: whether an unknown entity is an error depends on its first letter. Decode
`&#N;` / `&#xH;` to UTF-8 and reject unknown names and malformed references.

Same parser: a comment or processing instruction after the root element (`<a/><!-- c -->`)
is well-formed XML but is rejected with "trailing content after root element".
