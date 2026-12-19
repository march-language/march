# `[P1]` `Yaml.parse` silently drops whatever follows the first top-level value (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```
Yaml.parse("a:\n- 1\n- 2")         -- Ok(YMap([("a", YNull)]))       the list is lost
Yaml.parse("- - 1\n  - 2\n- 3")    -- Ok(YSeq([YStr("- 1")]))
Yaml.parse("a: 1\n  b: 2")          -- Ok(YMap([("a", YInt(1))]))
Yaml.parse("a: [1, 2]]")             -- Ok, the stray `]` ignored
```

The first is the common "sequence at the key's own indent" style. A second `---` document is
dropped the same way.

Cause: `Yaml.parse` (`stdlib/yaml.march:978`, the `match parse_block(st3, 0)`) does `Ok((v, _)) -> Ok(v)` and never checks
that the parser reached the end of input. At minimum return `Err` on leftover content; the
key-indent sequence and nested `- - x` forms need real support.

## Fixed (2026-12-19)

`Yaml.parse` now reads the forms it used to drop, then refuses anything left over:

- A `- ` at a mapping key's own column right after `key:` opens that key's sequence
  (`block_map`, via `seq_dash_at`), and a sequence item that is itself `- x` opens a nested
  sequence (`block_seq`). `-1` and `-x` stay scalars.
- `key: # comment` and `- # comment` followed by an indented block now open that block. They
  used to give `YNull` and drop the block: `.github/workflows/nightly.yml` parsed to a 79-byte
  value, losing everything after `workflow_dispatch:`.
- After the top-level value, `finish_document` skips whitespace, blank lines and comments. A
  `...` line at column 0 ends the document (comments may follow it). A `---` line is
  `multiple documents are not supported`; anything else is `unexpected content after the
  document` at its line and column.
- A plain `|` or `>` value (with chomping or indent indicators) is `block scalars (| and >)
  are not supported`, at the header. Without this the body would have been reported as
  leftover content, a confusing message for the commonest unsupported form.
- `\r\n` line ends count as blank in `skip_blank_lines` and after a quoted value.

Repo check (plan Step 3): all 17 tracked `.yml`/`.yaml` files parsed `Ok` before. After, 15
are `Err`, every one at its first block scalar (`run: |` and the like); `deploy-pages.yml` and
`docs/_config.yml` stay `Ok`. Each was losing data before: the block scalar parsed as the
string `"|"` and its body, plus everything after it at a lower indent, was dropped. With the
block-scalar bodies replaced by a plain word, all 17 parse `Ok` both before and after, and the
parsed values are identical except `nightly.yml`, which before lost everything after
`workflow_dispatch:` to the comment on that line.

Tests: `test/stdlib/test_yaml.march`, describe "Whole document".

### Review follow-up (2026-12-19)

Comments and blank lines before the leading `---` are skipped (`parse` used `skip_ws` only, so
`# header\n---\na: 1\n` failed with "unexpected content after the document" at 3:0). A `%YAML`
or `%TAG` directive line is now `directives (%YAML, %TAG) are not supported` rather than
"multiple documents are not supported".
