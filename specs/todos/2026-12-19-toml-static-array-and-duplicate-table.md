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
