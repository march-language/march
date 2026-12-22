# `[P3]` Yaml: block scalar edge cases accepted or reported badly (2026-12-19)

Found in review of PR #1577 (block scalars); all predate it or were left as is there.
Reproduced on main with `Yaml.parse`:

| input | result | expected |
|---|---|---|
| `"k: \|\n  a\n\t\nz: 1\n"` | `Ok(k: "a\n", z: 1)` | an error: a tab where the scalar's indentation is |
| `"k: \|\n  a\n\t\n  b\n"` | `Err("unexpected content after the document", 4, 2)` | the same tab error, at line 3 |
| `"k: >#comment\n  a\n"` | `Ok(k: "a\n")` | error: a comment after a header needs a space before `#` |
| `"a: \|1 2\n  x\n"` | `Err("unexpected content after the document", 2, 2)` | "invalid block scalar header" at line 1 |

- **Tab-only line.** The body reader ends the scalar at a line starting with a tab before the
  content indent (`specs/progress/2026-12-19-yaml-block-scalars.md`, "Tabs are not
  indentation"). YAML forbids tabs in indentation, so this should be an error, not the end
  of the scalar; today it either drops into the parent silently or errors two lines later
  with an unrelated message.
- **`>#comment`.** `collect_to_eol` treats `#` as a comment anywhere; the spec requires
  whitespace before it. Listed as "Not supported (deliberately)" in the progress file; filed
  so the decision is visible.
- **`|1 2`.** Anything after a valid header other than a comment should be the header
  error, at the header.

## Fix

In `stdlib/yaml.march` (block scalar header and `bs_lines`): reject a tab in the
indentation of a body line with a positioned error; require a space before `#` after a
header; report trailing junk after a header as "invalid block scalar header". Add each row
to `test/stdlib/test_yaml.march`'s "Block scalars" group.

## Fixed (2026-12-21)

- `block_scalar` looks at the line that ended the body. A tab in its indentation is
  "a tab cannot be used as indentation", at the tab.
- A `#` starts a comment only after white space. The three line scanners (value, key, key
  look-ahead) now share one test, `comment_at`. So `>#comment` is a header error, `k: b#c` and
  `u: http://h/p#top` keep their text (it was cut at the `#`), `a#b: 1` is a key, and the colon
  in `- x # note: y` no longer makes a mapping.
- A value starting with `|` or `>` is a header or an error, as YAML does not let a plain scalar
  start with either: `|1 2`, `| x` and `>= 3` are "invalid block scalar header" at the header.
  PR #1577 had kept the last two as strings.

Two neighbours on the same lines, both silently wrong: the first key of a mapping may hold a colon
(`a:b: 1` was one string), and a line without a colon inside a mapping is "expected ':' after key"
(it took the next line's text as its value).

Checked against PyYAML on 40,000 generated documents (headers, comments, tabs, LF and CRLF): no
wrong value. What still differs: tabs used as separators, which YAML allows and PyYAML rejects;
multi-line plain scalars, which `Yaml.parse` rejects; and a leading blank line wider than the
content, an error here as the spec says. The 17 YAML files in the repo parse as before.

Tests: `test/stdlib/test_yaml.march`, "Block scalars" and "Comments and keys on a line".
