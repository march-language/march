# `[P3]` Yaml: multi-line double-quoted scalars are not folded; `#` comments leak into flow sequences (2026-12-19)

Found in review of PR #1577; both predate it. Reproduced on main with `Yaml.parse`:

| input | result | expected (YAML 1.2, PyYAML) |
|---|---|---|
| `"a: \"one\n  two\"\n"` | `YStr("one\n  two")` | `"one two"` |
| `"a: [1, # c\n  2]\n"` | `YSeq([YInt(1), YStr("# c\n  2")])` | `[1, 2]` |

- **Quoted folding.** In a multi-line double-quoted (and single-quoted) scalar, a line break
  plus the next line's leading white space folds to one space, and an empty line to `\n`.
  `Yaml.parse` keeps the break and the indentation verbatim.
- **Comments in flow collections.** A `#` after white space starts a comment in flow
  context too, running to the end of the line. Inside a multi-line `[...]` (and likely
  `{...}`) the comment and the following item are read as one plain scalar.

`Yaml.to_string` never writes either form (it escapes `\n` and writes flow collections on
one line), so its round trips are unaffected; hand-written files are not.

## Fix

In `stdlib/yaml.march`: fold line breaks in quoted scalars per the spec (keeping escaped
breaks `\` + newline); skip `#` comments to end of line in the flow scanner. Tests in
`test/stdlib/test_yaml.march`.
