# `[P3]` `Toml.parse` still differs from TOML 1.0 in strings, inline tables and number bases (2026-12-21)

Found by comparing `Toml.parse` with Python's `tomllib` while fixing
`specs/progress/2026-12-19-toml-static-array-and-duplicate-table.md`. All predate that fix.

**Wrong value, no error**

| input | `Toml.parse` | TOML 1.0 |
|---|---|---|
| `a = {b.c = 1}` | key `"b.c"` | `{b = {c = 1}}` |
| `a = "\u0041"` | the text `\u0041` | `"A"` |

**Accepted but invalid**

- A key twice in one inline table: `a = {b = 1, b = 2}` keeps both entries.
- Text after a header on its line: `[a] b = 1`.
- A trailing comma in an inline table, the escape `\/`, a control character in a string or a
  comment, and a lone CR as a line end.

**Valid but rejected**

- `0x1F`, `0o17`, `0b11`.
- A line-ending backslash in `"""` strings, and one or two quotes right before the closing
  delimiter (`"""x""""`).
- Dates and times (a clear error; `TDatetime` exists but nothing produces it).

**Entry order.** Entries of a table opened by a header come out last to first
(`[a]`, `x = 1`, `y = 2` gives `[("y", 2), ("x", 1)]`), while the top level is in document order,
except that a table a later line adds to moves to the end.

For the inline table rows, insert with `set_key` into a node list and freeze the result, as the
document does.
