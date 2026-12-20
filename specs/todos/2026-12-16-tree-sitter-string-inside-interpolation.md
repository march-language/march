# tree-sitter: a string literal inside `${...}` breaks the parse

`[P3]` Tooling (editor highlighting). Logged 2026-12-16.

The compiler accepts `println("${"a"}")` and `"x: ${Some("b")}"`, but
`tree-sitter-march/grammar.js` lexes a string as one atomic token
(`string: _ => token(seq('"', repeat(choice(/[^"\\]+/, ...)), '"'))`), so the first `"`
inside the interpolation ends the string and the rest is an ERROR node.

Found when `test/native/show_container_strings.march` (PR for quoting Strings inside
containers) failed `scripts/check-tree-sitter.sh`. The fixture now binds those values to
names first (`let istr = "c"` then `"${istr}"`), which prints the same and parses.
`test/imports/glob_to_string_interp.march` (2026-12-20) does nest one
(`${Result.is_ok(parse("[1]"))}`) and is listed in `tree-sitter-march/known-failures.txt`
for it; remove that entry when the grammar is fixed (the check goes red on a stale entry).

## Fix

Tokenize `${ ... }` inside a string: an external scanner in
`tree-sitter-march/src/scanner.c` that tracks brace depth, with `string` becoming
`seq('"', repeat(choice(string_content, escape, interpolation)), '"')` and
`interpolation: seq('${', $._expr, '}')`. Keep the comment-swallowing guard the current
`token()` wrapper exists for. Then add a corpus case with nested strings.
