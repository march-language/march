# `forge notebook` cannot run `examples/intro_notebook.mnb` (2026-11-19)

Found while migrating the notebook's `print` cells to `println` (ocap phase 4
PR B final review, Minor 10). `forge/tasks/notebook.march` wraps every cell in
`mod NotebookRunner do fn main() do ... end end`:

- the generated module declares no `needs`, so any cell that prints is rejected
  (`cap_needs`: `main` is granted nothing);
- cells that define functions (`fn square(n) do ... end`) land inside `main`'s
  body, so they are local functions, not declarations later cells can share by
  name across a module boundary (worth checking once the rest typechecks);
- the example's `List.fold_left(0, nums, ...)` cells pass arguments in the wrong
  order for today's `List.fold_left` and fail to typecheck.

What to do: have the runner emit `needs IO.Console` (or the union the cells
need), fix the example, and add a test that
runs the example notebook.

## Fixed (2026-12-16)

`forge notebook examples/intro_notebook.mnb` now renders the notebook with all nine cells
evaluated. Five things were broken, not three; each one alone stopped the command:

1. **The command line.** `notebook` was a Cmdliner group with a `serve` subcommand and a
   default term. A group reads the first positional word as a subcommand name, so
   `forge notebook FILE` was `unknown command FILE. Must be serve` (it worked only as
   `forge notebook -o OUT FILE`). `notebook` is now one plain command that takes the words
   itself; a leading `serve` still starts the live server (`forge/bin/main.ml`).
2. **The stdlib was loaded twice.** The shim ran the renderer with `MARCH_LIB_PATH=<stdlib>`.
   The compiler loads every file under a `MARCH_LIB_PATH` directory as user code, so each
   stdlib `derive` was an `overlapping_impl` error. It now sets `MARCH_STDLIB`, as
   `Archive_store.run_task` does (`forge/lib/cmd_notebook.ml`).
3. **The renderer did not typecheck.** `forge/tasks/notebook.march` joined a `FileError` to a
   `String` in three places (`File.read`/`File.write` return `FileError` since the ocap work).
   It now uses `to_string(msg)`.
4. **No `needs` on the generated module.** It now declares `needs IO`: the cells are the user's
   own program, so `main` gets the whole family, not `IO.Console` only.
5. **The example.** `List.fold_left(0, nums, f)` is now `List.fold_left(nums, 0, f)` (twice).

The second bullet of the report is not a bug: a `fn` defined in one cell is a local function
of `main`, and a later cell can call it (the example's `sum_of_squares`, checked by the test).

Test: `forge/test/test_notebook_render.ml` (own rule in `forge/test/dune`, hermetic like
`test_entry_rule`). It runs the built `forge notebook` on a copy of the example and checks
that no cell is an error cell and that the outputs are there, and that a cell which does not
typecheck IS an error cell. Both cases fail without the fix.

Not changed: the renderer still exits 0 when a cell fails (the error is in the HTML), and it
still writes its generated program to the fixed path `/tmp/__forge_notebook_runner__.march`,
so two `forge notebook` renders at once can read each other's program.
