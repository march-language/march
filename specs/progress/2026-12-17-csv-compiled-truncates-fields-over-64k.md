# `[P1]` Compiled `Csv` silently truncates a field longer than 65535 bytes (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```march
let _ = Authority.must(File.write("big.csv", String.repeat("x", 70000) ++ ",y\n"))
Authority.must(Csv.read_csv("big.csv"))   -- field sizes
```

Interpreter: `[[70000, 1]]`. Compiled: `[[65535, 1]]`, no error. Compiled only.

Cause: `csv_parse_row_fields` in `runtime/march_runtime.c` uses a fixed `char buf[65536]`
with `if (buf_len < 65535)` guards. Grow the buffer.

## Resolution (2026-12-19)

`csv_parse_row_fields` (`runtime/march_runtime.c`) keeps the field in a heap
buffer that doubles as it fills, freed before every return, so a field of any
size is read whole. Fixed together with
`2026-12-17-csv-interp-and-compiled-disagree.md`, which rewrote the reader;
pinned by the `big_plain` (70,000 bytes) and `big_quoted` (80,000 bytes with
newlines) rows of `test/native/csv_reader_parity.march`.
