# `[P4]` The formatter refuses a file with a bare carriage return

Logged 2026-12-26. Found by the damaged copies in
`selfhost/test/test_selfhost.ml` (group `format`), once a refusal was
printed: 2 of 3000 copies, both with one `\r` byte added in the middle of a
line of code.

The lexer counts a bare `\r` as a line break (`newline = '\r' | '\n' |
"\r\n"` in `lib/lexer/lexer.mll`), so every span after it is one line
later. The formatter splits the source on `\n` only (`cur_lines` and
`scan_source` in `lib/format/format.ml`). When it copies a declaration from
the source by line number it takes one line too many: the module's `end` is
copied with the last function and then printed again. The round-trip check
catches it ("A file may have only one top-level `mod`"), so the file is left
as it was, but it cannot be formatted.

Witness: `test/native/native_arr_fold.march` with a `\r` put between
`println` and `(` on line 35.

`selfhost/format.march` has the same behaviour, on purpose: it is held equal
to the OCaml formatter. Fix both together.

A fix must split lines where the lexer does, and that depends on context: a
bare `\r` is a line break in code, in a block comment and in a triple-quoted
string, but not in a plain string literal, where it is a character of the
string. A `\r\n` pair is one break everywhere.

Files with `\r\n` endings are not affected. A bare `\r` as a line ending is
the classic Mac OS convention; no file in the repository has one.
