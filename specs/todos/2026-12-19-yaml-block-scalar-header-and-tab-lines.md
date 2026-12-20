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
