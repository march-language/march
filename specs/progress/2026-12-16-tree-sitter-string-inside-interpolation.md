# tree-sitter: a string literal inside `${...}` breaks the parse

`[P3]` Tooling (editor highlighting). Logged 2026-12-16.

The compiler accepts `println("${"a"}")` and `"x: ${Some("b")}"`, but
`tree-sitter-march/grammar.js` lexes a string as one atomic token
(`string: _ => token(seq('"', repeat(choice(/[^"\\]+/, ...)), '"'))`), so the first `"`
inside the interpolation ends the string and the rest is an ERROR node.

Found when `test/native/show_container_strings.march` (PR for quoting Strings inside
containers) failed `scripts/check-tree-sitter.sh`. The fixture now binds those values to
names first (`let istr = "c"` then `"${istr}"`), which prints the same and parses.
No other `.march` file in the repo nests a string literal in an interpolation.

## Fix

Tokenize `${ ... }` inside a string: an external scanner in
`tree-sitter-march/src/scanner.c` that tracks brace depth, with `string` becoming
`seq('"', repeat(choice(string_content, escape, interpolation)), '"')` and
`interpolation: seq('${', $._expr, '}')`. Keep the comment-swallowing guard the current
`token()` wrapper exists for. Then add a corpus case with nested strings.

## Fixed (2026-12-20)

`string` is `seq('"', repeat(choice(_string_content, _escape_sequence, interpolation)),
token.immediate('"'))` now, with `interpolation: seq(token.immediate('${'), _expr, '}')`.
The text comes from a new external token, `_string_content`, in `src/scanner.c`: a run up
to a `"`, a `\` or a `${` (a `$` not followed by `{` is text). The scanner runs before the
lexer and claims the text first, so a `--` or whitespace inside a string is never lexed as
an extra: the comment-swallowing guard the old `token()` wrapper existed for. The escape,
the `${` and the closing quote are immediate tokens. No brace depth is tracked: inside
`${…}` the parser is in expression context, where `_string_content` is not valid, so
nested braces (a record) and nested strings parse as ordinary expressions. Content and
escapes are hidden, so a string with no interpolation is still a bare `(string)`.
Triple-quoted strings stay one token.

Highlighting: `(interpolation ["${" "}"] @punctuation.special)` in both query sets
(`tree-sitter-march/queries/highlights.scm`, `zed-march/languages/march/highlights.scm`).

Test: corpus case "String with interpolations holding strings" in
`tree-sitter-march/test/corpus/literals.txt` (nested string, a constructor with a string,
a record inside `${…}`, a `--` and a lone `$` in the text). `scripts/check-tree-sitter.sh`
is green with tree-sitter-cli 0.26.7 (2162/2165, the 3 known failures unchanged).
`test/imports/glob_to_string_interp.march` (open PR #1589) should parse with this grammar;
whichever of the two PRs merges second must drop its `known-failures.txt` entry.
