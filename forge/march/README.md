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
3. Give the command to the March program: a case in `forge.march`, and a
   `March_program.run_or` call where `forge/bin/main.ml` runs the command.
4. The OCaml module stays as the fallback until forge always ships with the
   March program. A change to one is a change to both.

## What is here

| March | Ports | Module |
|---|---|---|
| `deptree.march` | `forge/lib/deptree.ml` | `ForgeDeptree`: the dependency tree as text; the paths from the root to a package |
| `depgraph.march` | nothing (the OCaml module and its Datalog engine were removed) | `ForgeDepgraph`: reachable packages, packages on a cycle, paths and a proof, on `stdlib/datalog.march` |
| `toml.march` | `forge/lib/toml.ml` | `ForgeToml`: forge's own reader for `forge.toml`, with the line of every section and key |
| `project.march` | part of `forge/lib/project.ml` | `ForgeProject`: a project's name and `[deps]`, every check that rejects a manifest, and where an installed dependency lives |
| `graph.march` | (the `Hashtbl` in `cmd_tree.ml`) | `ForgeGraph`: a dependency graph as data, and the pure lookup function over it |
| `cmd_tree.march` | `forge/lib/cmd_tree.ml` | `ForgeCmdTree`: `forge tree` and `forge why` |
| `capgraph.march` | nothing | `ForgeCapgraph`: which dependencies hold a capability, as Datalog rules over the dependency edges, each package's needs and the capability lattice |
| `cmd_audit.march` | nothing (the query has no OCaml version) | `ForgeCmdAudit`: `forge audit --why`: reads the facts file forge writes, prints the answer |
| `facts.march` | nothing | `ForgeFacts`: reads the fact lines `march facts` and `forge facts` print (schema, relations, escapes) into Datalog facts |
| `cmd_facts.march` | nothing (the queries have no OCaml version) | `ForgeCmdFacts`: `forge facts --rules` and `forge facts --why-cap`: rules over a program's facts |
| `forge.march` | the commands in `forge/bin/main.ml` | `ForgeMain`: the program |

Module and type names carry a prefix (`Forge...`, `Ft...`, `Fp...`) because
March has one global namespace for modules and one for types, and these files
are loaded next to the stdlib.

`ForgeToml` is not the stdlib `Toml` module. forge reads `forge.toml` with its
own small reader, which takes a bare `1.2.0` as a string and rejects some
things full TOML allows. A manifest must mean the same to both forges, so the
port keeps every rule and every error message.

## The program, and how forge uses it

`dune build` compiles `forge/march/forge.march` to `forge-march`, next to the
forge executable (the rule is in `forge/bin/dune`). By hand:

```bash
MARCH_LIB_PATH=forge/march march --compile -o forge-march forge/march/forge.march

forge-march tree [--cycles]
forge-march why [--explain] [--] PACKAGE
forge-march audit-why [--explain] FACTS_FILE
forge-march facts-query [--explain] FACTS_FILE RULES_FILE GOAL
forge-march facts-why [--explain] [--all] [--from FN] FACTS_FILE CAPABILITY
```

forge still parses the command line (options in any position, `--offline`,
`--help`, completions). For `tree` and `why` it then runs `forge-march` with
the plain form above and exits with its status
(`forge/lib/march_program.ml`). The program prints the output and its own
`error: ...` line.

forge looks for the program in this order:

1. `FORGE_MARCH_BIN`: a path, or `off` to run the OCaml code.
2. Next to the forge executable.
3. `../libexec/forge-march` from the forge executable.

If it finds none, it runs the OCaml code, which prints the same.
`FORGE_MARCH_TRACE=1` makes forge say on stderr which program it runs.

forge passes two things in the environment: `FORGE_OFFLINE=1` for
`--offline`, and `FORGE_MARCH_WARNED`, the manifests whose unknown-key
warnings it has already printed, so they are not printed twice.

## A command that is only half moved: `forge audit --why`

`forge audit --why CAPABILITY` is split where the compiler's parser is. OCaml
forge reads each dependency's capability set (that parses its `.march` files,
or runs `march caps`), takes the capability lattice from the compiler's own
table, and writes both to a facts file. It then runs
`forge-march audit-why FACTS_FILE`, which reads the dependency graph itself
and answers with the rules in `capgraph.march`. The file's format is at the
top of `cmd_audit.march`. There is no OCaml version of the query, so
`forge/test/test_audit_why.ml` is its reference: it works each answer out
with a plain closure and `Cap_lattice.cap_subsumes` and compares the whole
output.

## `forge facts`: the compiler's facts, rules in March

`forge facts` is split the same way. OCaml forge runs `march facts` on the
project's files (`lib/typecheck/typecheck_facts.ml` writes them from the
tables the capability checks fill), adds `pkg`, `depends` and `module_pkg`
lines, and writes the lot to a temporary file (`forge/lib/cmd_facts.ml`).
`forge-march facts-query` and `facts-why` load the file with `facts.march`
and run rules over it. `forge/test/test_facts.ml` is the reference: it
generates projects from a model, requires the facts to equal the model and to
sum to what `march caps` prints, and compares each `--why-cap` answer with a
plain breadth-first walk.

## What the test covers

`forge/test/test_forge_march.ml`, four cases:

1. 43 dependency graphs: tree, reachable set, cycles, paths, proof.
2. 490 manifests (57 written by hand, 33 `rlimit` values, 400 damaged copies
   with one character removed, added or changed): the parsed document with
   its line numbers or the error, the unknown-key warnings, then the project
   or the reason it is rejected. Also 15 paths and 11 `FORGE_OFFLINE` values.
3. The two programs on the same projects on disk, 35 runs: what they print,
   the exit status and stderr.
4. The handover: `forge` with the March program against `forge` with
   `FORGE_MARCH_BIN=off`, 45 command lines; what forge passes to the program
   and that its status comes back; and that forge finds the program dune
   built next to it.

Not covered: a run with `HOME` unset (OCaml forge stops at startup without
it).

## What comes next

Shipping. The release archives and `opam install forge` carry only `forge`,
so a released forge still runs the OCaml code for `forge tree` and
`forge why PKG`, and has no `tree --cycles` or `why --explain`: those two are
Datalog queries, the only Datalog engine is `stdlib/datalog.march`, and
without `forge-march` forge says that the program is missing. Once every way
of shipping forge ships `forge-march` too, `deptree.ml` and `cmd_tree.ml` can
go. See `specs/todos/2026-12-24-forge-depgraph-in-march.md`.
