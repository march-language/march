# `[P3]` `Toml.parse` accepts some invalid documents around arrays of tables and numbers (2026-12-19)

Found in review of PR #1572 (stdlib fuzz plan Tasks 11-12). All are accepted where TOML 1.0
says they are invalid, or give a misleading error.

- **A table header into a static array.** `descend_aot` (`stdlib/toml.march`) steps into any
  array whose last element is a table, because the value tree cannot tell an inline array from
  an array of tables. So `a = [{x = 1}]` then `[a.b]`, and `t.b = [1, {x = 1}]` then `[t.b.c]`,
  parse. The plan accepted this for `[[a]]` after an inline array of tables only.
- **A table defined twice inside one array element.** `[[a]]`, `[a.b]`, `x = 1`, `[a.b]`,
  `y = 1` parses. (`[t]` twice at the top level is the same pre-existing gap.)
- **Underscore right after `.`, `e` or a sign.** `1._5`, `1e_5` and `1.5e_3` parse:
  `digits_go` accepts a leading `_`. An underscore must sit between two digits.
- **Times give a misleading error.** `k = 07:30:00` now fails with "leading zeros are not
  allowed". Local times (and dates) are not supported at all, so the message should say that.

Fix: track how an array was made (or keep a side set of header-defined tables and arrays of
tables during `parse_document`), reject a leading `_` in `digits_go`, and detect a date or time
before the number path.

## Fixed (2026-12-21)

`parse_document` now builds a private tree of nodes that records how each table and array was
written (a value after `=`, a header, a step in a header path, a dotted key, an array of
tables) and turns it into a `TomlValue` at the end. The error markers that travelled as fake
`__toml_dup__` keys are gone; the tree functions return a `Result`.

- A header or dotted key into a value after `=` is a type conflict. That includes `[[a]]`
  after an inline array of tables, which the fuzz plan had accepted.
- A table defined twice is "table defined twice: NAME", at any level and inside an array
  element; so is a header over a table made by a dotted key. A dotted key into a table with
  its own header is an error too.
- An underscore needs a digit on both sides.
- A date or a time is "dates and times are not supported".

An array of tables keeps its elements newest first while parsing, and a header or key finds the
open table at the front of the list: 8,000 `[[a]]` elements took 10.5 s compiled and now take
0.1 s, 8,000 `[tN]` tables went from 7.4 s to 0.5 s.

Checked against Python's `tomllib` on 180,000 generated documents (headers, arrays of tables,
dotted keys, inline values, malformed numbers): same accept or reject and same value on every
one, where the old parser accepted about 4% of them wrongly. The order of table entries did not
change. Differences outside this todo: `specs/todos/2026-12-21-toml-remaining-spec-gaps.md`.

Tests: `test/stdlib/test_toml.march` ("a value after = is complete", "a table cannot be defined
twice", "tables that may still be opened or added to", "an underscore must sit between two
digits", "a date or a time says it is not supported").
