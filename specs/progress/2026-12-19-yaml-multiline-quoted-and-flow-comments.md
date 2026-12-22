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

## Fixed (2026-12-22)

- **Folding.** Both quoted scanners fold a line break (LF or CRLF) with the blanks around it into
  one space, and each empty line after it into a newline (`fold_skip`). A break after a
  backslash joins the lines and keeps the blanks before it. Escaped white space (`\t`, `\n`) is
  text and is never trimmed. A `---` or `...` line inside a quoted scalar is an error, so a missing
  closing quote is found there.
- **Flow collections.** Line breaks and comments may stand between any two tokens. A `#` after
  white space ends a plain item, and a plain item over several lines is folded too. This also
  fixes `["a"` with `]` on the next line (an error) and `{k:` with a quoted value on the next line
  (its quotes were kept in the string).
- **`- {a: 1}`.** The key look-ahead took a flow collection in a block sequence for a mapping whose
  key was `{a`, so `- {os: x, shard: y}` in this repo's own `ci.yml` read as
  `{"{os": "x, shard: y}"}`. A flow collection at the start of a line inside a block mapping is
  now an error.

Checked against PyYAML on 70,000 generated documents (nested flow collections, both quotes, comments
and breaks anywhere, LF and CRLF, a few random byte edits): no wrong value, where the old
parser misread about 20%. What still differs: a flow key with its colon on a later line and tabs
as separators, which YAML allows and PyYAML rejects, and the gaps in
`specs/todos/2026-12-22-yaml-remaining-spec-gaps.md`. All 17 YAML files in the repo give the same
value as PyYAML (one did not before). Parsing time stays linear in long quoted scalars, long runs of
blank lines and long commented lists.

Tests: `test/stdlib/test_yaml.march`, "Line folding in quoted scalars" and "Flow collections over
several lines".
