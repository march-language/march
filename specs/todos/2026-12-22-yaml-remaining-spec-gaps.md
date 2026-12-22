# `[P3]` `Yaml.parse` still differs from YAML 1.2 in escapes, plain scalars and flow items (2026-12-22)

Found by comparing `Yaml.parse` with PyYAML while fixing
`specs/progress/2026-12-19-yaml-multiline-quoted-and-flow-comments.md`. All predate that fix.
Anchors, aliases, tags, `? key` entries and several documents in one stream are documented as
unsupported and are not listed, except that `&x 1`, `*x` and `!!str 1` read as plain text
instead of failing.

**Wrong value, no error**

| input | `Yaml.parse` | YAML 1.2 |
|---|---|---|
| `a: "\x41\u00e9\0"` | `"x41u00e90"` | `"Aé"` and a NUL byte |

**Accepted but invalid**

- An unknown escape: `"\q"` is `"q"`.
- A line that starts with `:` inside a mapping (`: x`) is skipped.
- An empty flow item: `[1,,2]`, `[,1]`.
- A plain scalar starting with `}`, `]`, `,`, `@`, `` ` `` or `%`, one holding `: ` (`a: b: c`), and
  a `- ` after a key on the same line (`a: - 1`).
- `[` or `{` inside a plain flow item (`[a[b]`), and a `---` line inside a flow collection.

**Valid but rejected**

- A plain scalar over several lines in a block collection (`a: b c` then `  d`).
- A colon inside a plain flow item (`[http://x/y]`), a pair in a flow sequence (`[a: 1]`), and a flow
  key with no value (`{a, b: 1}`).
