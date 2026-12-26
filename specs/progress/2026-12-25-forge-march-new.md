# forge in March: `forge new`

The next command after the project loader
(`2026-12-25-forge-march-project-loader.md`). It was picked because it needs
nothing the stdlib lacks: it writes files and runs `git init`. The build
commands wait for `specs/todos/2026-12-25-stdlib-for-forge-build-commands.md`.

## What changed

- `forge/march/scaffold.march` (`ForgeScaffold`): a port of
  `forge/lib/scaffold.ml`. The texts of the files (`forge.toml`, the source
  and test files, the README, `.editorconfig`, `.gitignore`,
  `.march-lint.toml`), `snake_to_pascal`, and `scaffold`, which makes the
  directory, writes the files, copies the syntax reference when there is one
  and runs `git init`. The three fixed texts were generated from the OCaml
  string literals, not typed again.
- Errors are worded as OCaml words them: `mkdir: <reason> <name>` and
  `<path>: <reason>`, with the system's reason
  (`No such file or directory`, `Not a directory`, ...).
- `forge/march/forge.march`: `new [--lib | --tool] [--syntax-reference FILE]
  -- NAME`. forge finds the syntax reference (a file beside the stdlib of
  forge's own install, `Scaffold.find_syntax_reference`) and gives its path
  to the program; finding it stays in OCaml, with the rest of the front end.
- `forge/bin/main.ml`: `new` calls `March_program.run_or`. The OCaml code
  stays as the fallback.

## Checks (`forge/test/test_forge_march.ml`)

- Transcript: for 11 names (odd underscores, a non-ASCII first letter, a
  quote, a space, the empty name) the Pascal-case name, the README, the test
  file, and for each of the three kinds the manifest and the source file;
  and the three fixed texts.
- A new case, "forge new writes the same project from both": 16 forms of the
  command, each with `MARCH_STDLIB` at a directory with and without a syntax
  reference beside it. The OCaml code against forge handing over: stdout,
  status, stderr, every file and directory left (the repository git made
  included), the mode of the project directory and the text of its files.
  The case requires at least 14 runs that created a project, 10 that failed
  and 7 projects with the reference copied in.

17 deliberate breaks. 16 fail the test. One changes nothing that can be
seen: keeping the empty pieces of a name split at `_` (an empty piece
capitalizes to nothing).

## Not covered

- The bare program without forge: it gets the syntax reference's path from
  forge, so it is compared through forge only.
- A machine with no `git` or `mkdir` on `PATH`.
