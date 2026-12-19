# `[P2]` `Csv` reads the same file differently interpreted and compiled (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

| input | interpreter | compiled |
|---|---|---|
| `"a,b\rc,d\r"` | `[["a","bc"],["","d"]]` | `[["a","b"],["c","d"]]` |
| `a"b,c\nd,e\n` | `[["a\"b","c"],["d","e"]]` | `[["ab,c\nd,e\n"]]` |
| ` "a",c` | `[[" \"a\"","c"]]` | `[[" a","c"]]` |
| `""` at end of file, no newline | `[[""]]` | `[]` |
| a non-ASCII delimiter such as `"é"` | splits on its first byte | never splits |

The doc says a bare CR is a record separator, so the interpreter is wrong on the first row
(`lib/eval/eval_net.ml` appends the byte after `\r` to the current field). The compiled
reader (`runtime/march_runtime.c`, `csv_parse_row_fields`) toggles quote mode on any `"`,
not only at the start of a field, which swallows the rest of the file into one field; it
also drops a lone empty last field, and compares a signed `char` delimiter with an `int`.

## Resolution (2026-12-19)

The interpreter's state machine (`csv_scan_row`, `lib/eval/eval_net.ml`) is the
reference, and the C reader (`csv_parse_row_fields`, `runtime/march_runtime.c`)
is now a port of it:

- In `:rfc4180` mode a `"` opens a quoted field only at the start of a field;
  `""` inside one is a literal quote; after the closing quote any other byte is
  literal. ` "a",c` is `[[" \"a\"","c"]]` and `a"b,c` stays two fields.
- A lone `""` with no final newline is one empty field, `[[""]]`.
- A bare CR ends the row. The interpreter used to append the byte after it to
  the current field; that byte now goes back for the next row, through a
  one-byte pushback in the reader record (no seek: the source may be a pipe).
  The C reader already did this with `ungetc`.
- The delimiter is compared as an unsigned byte, so `"\xff"` splits.

A delimiter that is not exactly one byte (empty, or `"é"`) is now
`Err(CsvParseError("delimiter must be a single byte"))` from `Csv.each_row`,
`read_all` and `each_row_with_header`, before the file is opened; it used to
split on the first byte interpreted and never split compiled.

Pinned by `test/native/csv_reader_parity.march` (compiled and interpreted; the JS
target has no Csv). `MARCH_SANITIZE=1` could not run on this host (no clang ASan
runtime); the new C reader was instead built alone with gcc
`-fsanitize=address,undefined` over the same inputs and a 300,000-byte field,
with no reports.

Follow-up (2026-12-19, review): a failed `malloc`/`realloc` of the C reader's
field buffer or field array now takes the runtime's out-of-memory exit
(`march_alloc_oom`) instead of writing through NULL.
