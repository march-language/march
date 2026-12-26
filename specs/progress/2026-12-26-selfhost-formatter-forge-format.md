# The formatter in March, and `forge format` on it

The seventh forge command to move, and the first user of the parser written
in March outside the compiler's seam. `forge format` now parses, formats and
checks with March code; the OCaml formatter stays as the fallback and as
what `march fmt` and the language server run.

## What changed

- `selfhost/format.march` (`MarchFormat`): a port of `lib/format/format.ml`,
  2655 lines against 2285. `format_source(file, src)` gives
  the formatted text, the parse diagnostic, or why the output was refused
  (the round-trip check: the output must parse to the same tree and keep
  every comment in order).
- `selfhost/render.march` (`MarchRender`): a parse diagnostic as the text
  the compiler prints, a port of `render_diagnostic` and `render_fix_block`
  in `lib/errors/errors.ml` without colour. `forge format` prints it for a
  file that does not parse.
- Generated, committed, and checked for staleness by `@selfhost/runtest`:
  - `selfhost/ast_shape.march` and `selfhost/ast_spans.march`, two more
    outputs of `lib/wire/gen/gen_wire.ml` (modes `march-shape`,
    `march-spans`): a tree as text without spans, and the last line of any
    span in a declaration.
  - `selfhost/codes.march`, from the new `selfhost/gen/gen_codes.ml`: each
    diagnostic code's category and whether it has an explain page.
- `forge/march/cmd_format.march` (`ForgeCmdFormat`): a port of
  `forge/lib/cmd_format.ml`: the files under `lib/` and `test/`, `--check`,
  the write through a temporary file and a rename, and every message.
- `forge/march/forge.march`: `forge-march format [--check | --stdin-file F]`.
- `forge/bin/main.ml`: `format` calls `March_program.run_or`. For `--stdin`
  it reads standard input into a temporary file first.
- `forge/bin/dune`, `forge/test/dune`: `selfhost/` is on the library path of
  `forge-march`.
- `selfhost/lexdump.march`: modes `format`, `render` and `verify`.
- `scripts/affected.sh`: a change under `selfhost/` or `lib/format/` also
  runs the forge tests; `lib/errors/` and `specs/lang/errors/` also run the
  selfhost test.

## Checks

`selfhost/test/test_selfhost.ml`, group `format`: both formatters on every
input, compared as text (the formatted text, "does not parse", or the
refusal and its reason).

| Inputs | Result |
|---|---|
| 2293 corpus files | equal: 2232 formatted, 61 do not parse |
| 111 parser cases | equal: 54 formatted, 50 do not parse, 7 refused by both (`specs/progress/2026-12-26-fmt-refuses-seven-syntax-forms.md`) |
| 12 formatter cases, written for rules the corpus reaches rarely | equal |
| 316 lexer, filter and error cases | equal (none parses) |
| 3000 damaged copies | equal |
| 12 pairs for the round-trip check alone | the same verdict and reason |

Group `render`: every rejected input drawn by both renderers and compared.

`forge/test/test_forge_march.ml`, "forge format prints and writes the same
from both": 7 project trees, `format` and `format --check` on each, one from
a subdirectory, a second `format` after the first, and 6 texts through
`--stdin`. Each compares the OCaml code, the March program alone, and forge
handing over: stdout, stderr, exit status, and every file's permissions and
text afterwards.

Deliberate breaks: 35 single-line changes to the three March files. 31 turn
a test red. The other 4 change nothing that a parse diagnostic or the
formatter can reach: the comment bit of a line's flags (only "blank or not"
is read), the extra width of a match subject (`emit_wide` makes the same
choice without it), and in the renderer a note with an empty line and a span
that ends on a line with more digits than its first (a parse diagnostic has
neither).

## Found on the way

- The OCaml formatter refuses 7 of the 111 parser cases
  (`specs/progress/2026-12-26-fmt-refuses-seven-syntax-forms.md`). The port
  refused the same ones. Fixed since, in both.
- A rewritten file gets its old permissions less the umask, from both
  forges. The first March version used `cp -p` and kept the full mode; the
  test caught the difference once a tree had a group-writable file.

## Not done

`specs/todos/2026-12-26-selfhost-formatter-open-items.md`: `march fmt` and
the language server still use the OCaml formatter; the directory walk has no
inode check; `--stdin` goes through a temporary file; a formatter panic is
not caught; the renderer draws parse diagnostics only.
