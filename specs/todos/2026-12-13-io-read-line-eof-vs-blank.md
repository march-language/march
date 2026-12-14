`[P3]` `IO.read_line` cannot tell a blank line from end of input.

From a downstream report. `IO.read_line()` returns `Ok("")` both for an empty
line and at EOF (documented in stdlib/io.march; `march_io_read_line` returns
`""` when `getline` fails). A line-oriented program reading stdin cannot know
when to stop if blank lines are meaningful.

Proposal: add `IO.read_line_opt() : Result(Option(String), CapError)`, `None`
at end of input, keeping `read_line`'s signature. Needs a builtin in each
backend (interpreter, compiled runtime, JS) and the builtin tables
(compiler-builtin skill).
