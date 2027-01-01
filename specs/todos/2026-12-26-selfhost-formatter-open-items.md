# selfhost: what the March formatter and `forge format` in March still lack

Logged 2026-12-26.

`forge format` runs the formatter written in March
(`specs/progress/2026-12-26-selfhost-formatter-forge-format.md`). Open:

1. **`march fmt` and the language server still run the OCaml formatter**
   (`lib/format`). They are OCaml programs; using the March one needs March
   code linked into the compiler's process
   (`2026-12-26-selfhost-seam-open-items.md`, item 2). Until then the
   formatter exists twice, and `selfhost/test/test_selfhost.ml` is what keeps
   the two equal: a change to `lib/format/format.ml` must be made in
   `selfhost/format.march` too.
2. **A directory reached twice through a symbolic link.** OCaml knows a
   directory by its device and inode (`lib/fswalk`) and enters it once.
   `File.stat` gives no such identity, so `ForgeCmdFormat.collect` stops 64
   levels down instead: with a link back to an ancestor it visits the same
   files several times (formatting twice is harmless; `--check` counts a
   file more than once). Fix: a `File.stat` field, or a `File.identity`,
   that gives device and inode; then port `Fswalk.enter`.
3. **`--stdin` goes through a temporary file**, written by OCaml forge,
   because a March program can read standard input only a line or a byte at
   a time. Fix: an `IO.read_all`.
4. **A crash in the formatter stops the program.** OCaml catches the
   exception and reports "the formatter raised ..." for that file, then goes
   on. March has nothing to catch a panic with in the same task. The test
   corpus has no input that panics.
5. **Compile time.** `forge-march` now links the lexer, the filter, the
   parser with its tables, and the formatter: about 75 s at `--opt 2` in
   the container this was written in. `dune build` pays this after any
   change under `selfhost/` or `forge/march/`.
6. **The renderer draws parse diagnostics only**: no colour, no labels, no
   warning or hint titles, and a fix whose edits are in another file is not
   shown from that file. Enough for `forge format`; `forge check` output
   would need the rest.
7. **Edits that sort alike.** `render_fix_block` sorts a fix's edits with
   OCaml's structural `compare`, so two edits at the same line and column
   are ordered by their contents. The port keeps their order. No parse
   diagnostic has two such edits today.
