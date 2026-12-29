# `<island>` tags in `~H`: markup dropped, tags missed, props not compiling

**Causes** (`process_island_tags`, `lib/desugar/desugar.ml`).

- It looked at one string literal at a time, only at its start, and replaced the whole literal. So markup after a
  tag was dropped (a second island included), and a tag after other markup was never replaced. The literal after
  `props=${e}` was dropped whole for the same reason.
- With `props='{}'` it took the template's next hole as the props, wherever that was.
- Every node it generated had the template's span. The typechecker records types by span, so TIR lowering gave
  `to_json` the type IOList and compiled programs with an island with props were refused. The interpreter
  doesn't use those types, which hid it.

**Fix.** The pass scans the whole template as one text with a placeholder byte per hole, and replaces exactly the
tag (and an `</island>` directly after it). The context automaton decides whether a `<island` is in element
content; in a comment, a script or an attribute value it stays text. `html_tag_attrs` reads the attributes. Each
generated node has its own span (`Desugar_simulation.fresh_span`). Mistakes in a tag are reported as
`island_tag_invalid`.

**Not changed.** `create(props)` still runs twice per island, once for the JSON and once for the HTML.

Tests: `h_island_tags` in `test/test_compiler.ml`, `test/native/h_sigil_islands.march` (compiled) and
`test/errors/island_tag_invalid_1.march`.
