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

Module names carry a `Forge` prefix because March has one global module
namespace and these files are loaded next to the stdlib.

## Using them

They are library files, found through `MARCH_LIB_PATH`:

```bash
MARCH_LIB_PATH=forge/march march --compile -o prog prog.march
```

## What comes next

`forge tree` and `forge why` are the first commands that can move whole. They
need, in March: reading `forge.toml` (`Project.load`, on the stdlib `Toml`
module), finding an installed dependency's directory
(`Project.dep_root_dir`), and a `main` that parses the command line. Then a
March `forge` binary can own those two commands and OCaml forge can hand them
over. See `specs/todos/2026-12-24-forge-depgraph-in-march.md`.
