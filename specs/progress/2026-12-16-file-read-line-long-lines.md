`[P2]` Compiled `File.read_line` split a line longer than 4095 bytes. **Done 2026-12-16.**

Found while fixing the same flaw in `Process.read_line`. `march_file_read_line`
(`runtime/march_runtime.c`) read with `fgets` into a 4096-byte stack buffer:

- a longer line came back as several `Some` pieces (a 10000-byte line as
  4095 + 4095 + 1810);
- a line of exactly 4095 bytes was followed by a spurious `Some("")` (the
  next `fgets` read only the newline);
- `strlen` cut a line at an embedded NUL.

`File.with_lines` and `File.each_line` go through `File.read_line`, so they
had the same behaviour. The interpreter (`input_line`) was correct on length
but kept the `\r` of a CRLF terminator, which the compiled runtime strips, so
the two modes also disagreed on `"bb\r\n"` (3 bytes interpreted, 2 compiled).

## Fix

- `march_file_read_line` uses `getline` (no length cap), strips `\n` then
  `\r`, and frees the buffer, as `march_io_read_line_opt` and
  `march_process_read_line` already do.
- `file_read_line` in `lib/eval/eval_builtins.ml` strips a trailing `\r`.

## Test

`test_file_read_line_long_lines` in `test/test_codegen.ml`: a file with a
10000-byte line, a CRLF line, a blank line, a 4095-byte line and a 5000-byte
unterminated last line must print `10000 2 0 4095 5000`, then `eof after 5`,
interpreted and compiled.
