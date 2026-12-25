# forge in March: `forge tree` and `forge why` as a March program

The second step of moving forge to March (the first:
`2026-12-24-forge-march-first-modules.md`). The two commands now exist whole
in March, from reading `forge.toml` to printing.

## What was added (`forge/march/`)

- `toml.march` (`ForgeToml`): a port of `forge/lib/toml.ml`, forge's own
  line-based reader. Not the stdlib `Toml`: forge's reader takes a bare value
  as a string, keeps the line of every key, and has its own error messages.
- `project.march` (`ForgeProject`): the part of `forge/lib/project.ml` the two
  commands need. The project's name and `[deps]`; every check in
  `Project.load_from` that can reject a manifest, in the same order, with the
  same message (`pin_main`, the `grant` lists of four dependency sections,
  `[ffi]`, `[refine] rlimit` as OCaml's `int_of_string` reads it, the project
  type); `Filename.concat` / `dirname` / `is_relative`; and where an installed
  dependency lives (`dep_cache_dir` without a lockfile, `dep_root_dir`).
- `graph.march` (`ForgeGraph`): the graph as data with a pure lookup.
- `cmd_tree.march` (`ForgeCmdTree`): `run_tree`, `run_why`.
- `forge.march` (`ForgeMain`): `forge-march tree [--cycles]`,
  `forge-march why [--explain] PACKAGE`.

The rejecting checks matter for `forge tree` because a dependency whose
manifest is rejected shows as a leaf.

## How it is held equal

`forge/test/test_forge_march.ml` gained two things.

- 487 manifests go through both readers and both loaders: 54 written by hand,
  33 `rlimit` values, and 400 copies with one character removed, added or
  changed (fixed seed). Some hold form feeds, `$`, and text outside ASCII.
  The transcript has the parsed sections with line numbers, or the error with
  its line, then the project or the rejection. With the graphs it is 3,604
  lines.
- The two programs, OCaml `forge` and the compiled March one, run in the same
  directories with the same environment, 34 runs: version directories, a flat
  install (with a manifest, and with only `lib/`), two installed versions, a file where a version should be, rejected
  manifests, a package that is not installed, relative and absolute path
  dependencies, cycles, `FORGE_OFFLINE`, a subdirectory of the project, no
  project, and three rejected root manifests. Output, exit status and stderr
  must be equal.

All of it agreed on the first complete run.

Fifteen deliberate breaks of the March code were tried. Fourteen fail the
test: five in the reader (trimming, an unknown escape, a `#` inside a literal
string, a line number, a trailing comma), four in the loader (which source
wins, the `rlimit` bound, the order of the checks, offline mode), three in the
commands (a rejected manifest still read, the base of a path dependency, the
exit status), one more message, and a flat install seen only by its
`forge.toml`. Three of those passed at first and led to new cases: a form
feed, a `lib/`-only install, and a tighter `rlimit` bound. The one that still
passes takes a lone file as a version directory; no manifest can be under a
file, so neither command prints anything different.

## Found on the way

- A closure that captures a `Map` cannot be passed where a pure function is
  expected (`specs/todos/2026-12-24-closure-over-map-not-pure.md`).
  `ForgeGraph` is a list of pairs because of it.
- `doc` and `only` are keywords, so they cannot be parameter or variable
  names. The parse error points at the name and says only "I got stuck here".
- `march --check forge/march/graph.march` with `MARCH_LIB_PATH=forge/march`
  (the file is then both the entry and a library) reports `capture_into_pure`
  in `cmd_tree.march`. Checked alone, or with any other file as the entry, it
  is clean, and the program compiles. Not looked into.
- OCaml forge stops with `Failure("HOME not set")` at startup when `HOME` is
  unset, before it reads the command. Not changed here.

## What did not change

forge still runs the OCaml code for both commands. The handover is the next
step: `specs/todos/2026-12-24-forge-depgraph-in-march.md`.
