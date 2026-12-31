# `forge search` and `forge refactor` run in March

2026-12-30. Phases 4b and 4c of `specs/plans/2026-12-30-forge-in-march-plan.md`.

Both need the parser, so the compiler has a command for each:

- `march search --cache FILE --dir DIR... QUERY-OPTIONS` answers a query over the
  stdlib and some directories (`lib/search/search_cli.ml`);
- `march refactor VERB ... --root DIR [--dry-run]` changes the files and prints a
  line for each (`lib/refactor/refactor_cli.ml`).

`forge/march/cmd_search.march` and `cmd_refactor.march` find the project and its
dependencies, and report. The OCaml fallback calls the same two OCaml modules.

Bugs found and fixed, in both versions:

- **`forge refactor move` could lose the declaration.** It wrote the file the
  declaration came from first. When the new file could not be written (its
  directory does not exist), the declaration was gone from both. The new file is
  written first now.
- **`forge search` did not look in registry dependencies**, only in path and git
  ones. The case for them was a wildcard that gave no directories. It also passed
  no version, so of two cached versions of a git dependency it took none.
- **The search index was never refreshed.** `.march/search-index.json` was kept
  until `--rebuild` or a new format, whatever happened to the dependencies or the
  toolchain. A stamp of the files' paths, sizes and times is kept beside it.
- `forge search --json` without a query printed a sentence before the JSON.
- `forge refactor rename --pattern` with a bad pattern, and a file that cannot be
  written, ended with an internal error.
- **A notebook outside a project was taken for one of the project's.** From a
  project, `forge notebook serve ../notes/x.scrollmd` looked for forge.toml above
  the path as it was written, `project/../notes`, and found the project's.

The comparison test (`forge/test/test_forge_march.ml`) runs in four parts at once
and uses the `forge-march` that dune built, where every case compiled its own.
