# forge in March: hand `forge tree` and `forge why` over to the March program

The goal is a forge written largely in March. Done so far (2026-12-24):

- the Datalog engine (`stdlib/datalog.march`);
- the tree and graph modules (`specs/progress/2026-12-24-forge-march-first-modules.md`);
- the `forge.toml` reader, the project loader, the two commands and a program,
  `forge/march/forge.march` (`specs/progress/2026-12-24-forge-march-tree-why-program.md`).

The March program prints what OCaml forge prints for `tree` and `why`, and
`forge/test/test_forge_march.ml` holds that. forge itself still runs the OCaml
code. What is left:

1. **Hand over.** OCaml forge parses the command line as now, then runs the
   March program with the plain form (`tree [--cycles]`, `why [--explain]
   NAME`), setting `FORGE_OFFLINE=1` when `--offline` was given. Decide how
   the program is built and found. Building it with dune next to `forge.exe`
   (a rule that runs `march --compile`) is the simple choice; it makes the
   forge build depend on the March compiler and a C toolchain, which the
   repo's build already has but an `opam install` of forge alone may not.
   Running the March source through the interpreter per call (as
   `forge notebook` does) is too slow for a command.
2. **Unknown-key warnings.** OCaml forge warns on stderr about a key it does
   not know in any manifest it loads. Port `unknown_key_warnings` and its
   key tables to `ForgeProject` before the handover, or the warnings stop for
   these two commands.
3. **Delete the OCaml side** of what moved: `deptree.ml`, `depgraph.ml`,
   `cmd_tree.ml`, and, once no OCaml code calls it, `lib/datalog` (move
   `theory.march` next to the March engine, and replace
   `forge/test/test_datalog_port.ml` with tests of the March engine alone).
   `toml.ml` and `project.ml` stay until every command that reads a manifest
   has moved.

After that the same steps apply to the next command. Good candidates are the
ones that are mostly logic over files the project loader already reads:
`forge licenses`, `forge audit`, `forge outdated` (which also needs the
registry client).
