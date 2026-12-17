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
