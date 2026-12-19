# `[P2]` `Regex`: `\d`, `\s`, `\w` inside `[...]` are literal letters; matching splits UTF-8 (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```
Regex.find("[\\d.]+", "v1.25b")    -- Some("."),  expected Some("1.25")
Regex.find("[\\d]+", "abd12")      -- Some("d"),  expected Some("12")
Regex.find("[^\\s]+", "sass y")    -- Some("a"),  expected Some("sass")
```

Both engines. Cause: `parse_class_body` (`stdlib/regex.march:611-621`) maps `\x` to the
literal byte `x` for everything but `\n`, `\r`, `\t`.

Byte-oriented matching also splits characters, though the module doc calls `.` "any single
character": `Regex.find("é+", "ééé")` is `Some("é")`, `Regex.find_all(".", "é")` returns two
invalid one-byte strings, and `Regex.replace_all("[^a]", "_", "aéa")` is `"a__a"`.
`Regex.matches("a$b", "a$b")` is false while `Regex.matches("a^b", "a^b")` is true.

## Fixed (2026-12-19)

Two commits, as the plan asked.

**Class escapes.** A class is now `RAClass(Bool, List(ClassPart))` with
`ptype ClassPart = CPRange(Int, Int) | CPNotDigit | CPNotWord | CPNotSpace`.
`class_escape_parts` turns `\d`, `\w`, `\s` into ranges and `\D`, `\W`, `\S` into the negated
parts; `\n` `\r` `\t` are the control bytes and any other escaped character is itself (`\]`,
`\-`). A range `a-z` is one `CPRange` instead of 26 list entries.

**UTF-8.** `RALit` and `CPRange` hold codepoints. `next_cp(s, i)` gives the codepoint at `i` and
its width, or the raw byte and 1 where the bytes are not well-formed UTF-8 (`cp_width` checks
the continuation bytes, so a truncated sequence never reads past the string). Both matchers
step by character: the NFA loops (`nfa_loop`, `nfa_find_loop`) advance by the width and seed
new starts only at character boundaries; the backtracking `match_at` uses `atom_width` and
tries the end offsets of a quantified run (`atom_run_ends`, longest first) instead of `pos + n`.
`find_all` now steps over an empty match with `next_search` (whole character), as `replace_all`
and `split` already did. Positions stay byte offsets. `\d` `\w` `\s` and case-insensitive
matching stay ASCII-only. The hot loops take a `b < 128` fast path and only decode non-ASCII
bytes.

Speed (plan Step 3), compiled `--opt 2`, ms, origin/main vs this branch:

```
matches("[0-9]+x", 1 MB ASCII)          544 / 426
find("w[a-z]*q", 1 MB ASCII)            531 / 498
find_all("[a-z_]+", 32 KB)             3150 / 2916
find_all("\\d+", 32 KB)                1015 /  966
replace_all("[^a-z]", "_", 32 KB)     11336 / 12012
```

Repeated runs on the shared machine varied by about 10%; nothing is consistently more than
10% slower, so no extra fast path was added. `find_all` on 1 MB, as the plan suggested, does
not finish on either version: the find family is quadratic in the input, filed as
`specs/todos/2026-12-19-regex-find-all-quadratic.md`.

Not changed: `^` in the middle of a pattern is a literal while `$` there is an error (the
`a$b` case was already fixed to be an error; see `test/stdlib/test_text_data_fixes.march`).

Tests: `test/stdlib/test_regex.march`, describes "class escapes" and "UTF-8" (both engines,
compared with `agree` / `agree_find`).

### Review follow-up (2026-12-19)

- `cp_width` checks the second byte's range per lead (RFC 3629): E0 needs A0..BF, ED 80..9F,
  F0 90..BF, F4 80..8F; C0, C1 and F5..FF never lead. Overlong forms (`\xE0\x81\x81` is not
  `A`, `\xE0\x80\xAF` is not `/`), surrogates and values above U+10FFFF are now read byte by
  byte, as on main, instead of being decoded to a codepoint.
- A byte that is not part of a valid sequence has the value `raw_base() + b` (`raw_base()` is
  0x110000), in the subject and in the pattern alike, so it is never equal to the codepoint
  with the same number: `find("é", "\xE9")` is `None`, and `\xE9+` in a pattern matches a run
  of raw `\xE9` bytes.
- Behaviour change, stated in the CHANGELOG: a raw-byte class such as `[\x80-\xff]` matched
  the bytes of valid characters on main (`find_all("[\x80-\xff]+", "a€b éc")` was
  `["€", "é"]`; `replace_all("[\x80-\xff]", "?", "a€b")` was `"a???b"`). Now it matches only
  raw bytes (`[]` and `"a€b"`). Keeping the old result would need byte-level matching inside a
  character-level engine (three `?` for one `€`), so it was not kept; `[^\x00-\x7f]` matches
  any non-ASCII character.

Tests: describe "UTF-8", "malformed UTF-8 is read byte by byte" and "a raw byte matches only
the same raw byte".
