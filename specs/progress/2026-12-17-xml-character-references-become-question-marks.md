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

## Fixed (2026-12-19)

`parse_entity_at` (`stdlib/xml.march`) now reads a name up to `;` and accepts only the five
predefined entities; any other name is `unknown entity &NAME;` (no DTD is read, so none is
defined). `&#N;` and `&#xH;` are decoded with `String.from_codepoint`. The value is accumulated
digit by digit and stops as soon as it passes U+10FFFF, so a 100-digit reference is an error
and never overflows. No digits, a non-digit, uppercase `X`, 0, a surrogate and a value above
U+10FFFF are `invalid character reference`; a reference with no `;` is `unterminated entity
reference`. Error positions point at the `&`.

After the root element, `epilog` skips whitespace, comments and processing instructions (they
are not kept, like the prolog's). Any other content is still `trailing content after root
element`.

Tests: `test/stdlib/test_xml.march`, describes "Character references" and "After the root".

### Review follow-up (2026-12-19)

A character reference must name an XML 1.0 `Char` (`is_xml_char`): tab, LF, CR,
U+0020..U+D7FF, U+E000..U+FFFD, U+10000..U+10FFFF. So `&#1;`, `&#x1F;`, `&#xFFFE;` and
`&#xFFFF;` are `invalid character reference` like `&#0;`.
