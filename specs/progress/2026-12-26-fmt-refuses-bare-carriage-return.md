# The formatter refused a file with a bare carriage return

Logged 2026-12-26, fixed 2026-12-26. Found by the damaged copies in
`selfhost/test/test_selfhost.ml` (group `format`): 2 of 3000 were refused,
both with one `\r` byte added in the middle of a line of code.

**Cause.** The lexer counts a bare `\r` as a line break (`newline` in
`lib/lexer/lexer.mll`), so every span after it is one line later. The
formatter counted lines by `\n` only. When it copied a declaration from the
source by line number it took one line too many: the module's `end` was
copied with the last function and then printed again. The round-trip check
caught it, so no file was damaged, but such a file could not be formatted.

**Fix.** `normalize_breaks` in `lib/format/format.ml`, and the same in
`selfhost/format.march`: before formatting, and before listing comments for
the round-trip check, every `\r` that the lexer counts as a line break is
written as `\n`. After that, splitting on `\n` gives the lexer's lines, and
no other code in the formatter had to change.

It follows the lexer's states, because the answer depends on context:

- code, a line comment, a block comment, a triple-quoted string: a break;
- a plain string: a character of the string, kept;
- `${...}`: code again, with the lexer's own brace depth;
- `\r\n`: one break already, left alone. CRLF files format as before.

So a formatted file has `\n` where it had a bare `\r`, and parses to the same
tree. A source with no `\r` is not scanned.

## Checks

- `test/test_fmt.ml`, "bare carriage return": one per context, and a file
  whose every line ends in `\r`.
- `selfhost/test/test_selfhost.ml`: 11 new formatter cases; both formatters
  print the same text, none refused. Also equal on the corpus and 3000
  damaged copies.
- The two refused copies format, and `march fmt --check` accepts the result.
- 9 deliberate breaks of the March side, one per state: all red. Two were
  green at first and needed a case (a string straight after a comment that
  ends in `\r`; a quote after a nested block comment).
