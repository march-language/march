# forge in March

forge is an OCaml program (`forge/bin`, `forge/lib`). The goal is a forge
written largely in March. This directory holds the parts that have moved.

## How a module moves

1. Port the OCaml module to a March module here. Keep it pure where the OCaml
   one is pure: take the outside world as arguments.
2. Add its questions to `forge/test/test_forge_march.ml`. That test asks the
   OCaml module and the March module the same questions on generated inputs
   and compares the answers line by line. Break the March module on purpose
   and see the test fail before trusting it.
3. The OCaml module stays, and forge keeps calling it, until a March forge
   binary owns the command that uses it. A change to one is a change to both.

## What is here

| March | Ports | Module |
|---|---|---|
| `deptree.march` | `forge/lib/deptree.ml` | `ForgeDeptree`: the dependency tree as text; the paths from the root to a package |
| `depgraph.march` | `forge/lib/depgraph.ml` | `ForgeDepgraph`: reachable packages, packages on a cycle, paths and a proof, on `stdlib/datalog.march` |
| `toml.march` | `forge/lib/toml.ml` | `ForgeToml`: forge's own reader for `forge.toml`, with the line of every section and key |
| `project.march` | part of `forge/lib/project.ml` | `ForgeProject`: a project's name and `[deps]`, every check that rejects a manifest, and where an installed dependency lives |
| `graph.march` | (the `Hashtbl` in `cmd_tree.ml`) | `ForgeGraph`: a dependency graph as data, and the pure lookup function over it |
| `cmd_tree.march` | `forge/lib/cmd_tree.ml` | `ForgeCmdTree`: `forge tree` and `forge why` |
| `forge.march` | the two commands in `forge/bin/main.ml` | `ForgeMain`: the program |

Module and type names carry a prefix (`Forge...`, `Ft...`, `Fp...`) because
March has one global namespace for modules and one for types, and these files
are loaded next to the stdlib.

`ForgeToml` is not the stdlib `Toml` module. forge reads `forge.toml` with its
own small reader, which takes a bare `1.2.0` as a string and rejects some
things full TOML allows. A manifest must mean the same to both forges, so the
port keeps every rule and every error message.

## The program

```bash
MARCH_LIB_PATH=forge/march march --compile -o forge-march forge/march/forge.march

forge-march tree [--cycles]
forge-march why [--explain] PACKAGE
```

It prints what `forge tree` and `forge why` print, byte for byte, and exits
with the same status (1 with `error: ...` on stderr when the command fails).
It takes only these plain forms and exits 2 on anything else: OCaml forge
still owns the command line, with its option prefixes, `--help` and
completions.

Two things it does not do yet:

- It prints no warning for an unknown key in a `forge.toml`. OCaml forge
  prints those on stderr. They change no result.
- OCaml forge has a global `--offline` flag. The program reads only the
  `FORGE_OFFLINE` variable, so a caller turns the flag into the variable.

## What the test covers

`forge/test/test_forge_march.ml`, three cases:

1. 43 dependency graphs: tree, reachable set, cycles, paths, proof.
2. 487 manifests (54 written by hand, 33 `rlimit` values, 400 damaged copies
   with one character removed, added or changed): the parsed document with
   its line numbers or the error, then the project or the reason it is
   rejected. Also 15 paths and 11 `FORGE_OFFLINE` values.
3. The two programs on the same projects on disk, 34 runs: what they print,
   the exit status and stderr.

Not covered: a run with `HOME` unset (OCaml forge stops at startup without
it).

## What comes next

The handover. OCaml forge runs the March program for `tree` and `why`, and
then `deptree.ml`, `depgraph.ml` and `cmd_tree.ml` can go. That needs a
decision on how the March program is built and shipped next to `forge`. See
`specs/todos/2026-12-24-forge-depgraph-in-march.md`.
