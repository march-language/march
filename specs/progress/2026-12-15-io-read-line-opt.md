`[P3]` `IO.read_line` cannot tell a blank line from end of input. **Done 2026-12-15.**

From a downstream report. `IO.read_line()` returns `Ok("")` both for an empty
line and at EOF (`march_io_read_line` returns `""` when `getline` fails, the
interpreter catches `End_of_file` the same way). A line-oriented program
reading stdin could not know when to stop if blank lines are meaningful.

## Fix

`IO.read_line_opt() : Result(Option(String), CapError)` in `stdlib/io.march`:
`Some(line)` for every line, blank ones included, and `None` only at end of
input. `IO.read_line()` keeps its signature and behaviour.

It is a new `IO.Console` builtin, `io_read_line_opt : Unit -> Option(String)`:

- interpreter: `lib/eval/eval_builtins.ml` (`input_line`, `End_of_file` -> `None`);
- compiled: `march_io_read_line_opt` in `runtime/march_runtime.c`, `getline`
  with no length cap, returning the string or NULL (Option(String) is
  niche-encoded, as for `march_file_read_line`);
- tables: `typecheck_builtins` (type and cap), `cap_ops`, `cap_symbols`,
  `llvm_builtins` (row and preamble declare), `defun`, `purity`,
  `refine_term` (event builtins), `shell_ident`.

The mock `IO.Console` handler gains an `io_read_line_opt` field (it is derived
from the cap table), so `test/test_cap_dict.ml` and
`test/errors/mock_handler_field_1.*` list it.

The JS target has no stdin, like `io_read_line`.

## Test

`test/test_codegen.ml`, "IO.read_line_opt: Some(\"\") for a blank line, None at
end of input": stdin with blank lines, a CRLF line and an unterminated last
line, interpreter and compiled. A runtime that treats a blank line as `None`
fails it (`[a]` then `eof after 1`).
