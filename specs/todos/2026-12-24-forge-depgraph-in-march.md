# forge in March: `forge tree` and `forge why` as the first whole commands

The goal is a forge written largely in March. Done so far (2026-12-24,
`specs/progress/2026-12-24-forge-march-first-modules.md`): the Datalog engine
(`stdlib/datalog.march`), and the two pure modules behind `forge tree` and
`forge why`, `forge/march/deptree.march` and `forge/march/depgraph.march`,
held equal to the OCaml ones by `forge/test/test_forge_march.ml`.

forge itself still runs the OCaml modules. Next steps, in order:

1. **`Project` in March.** `forge tree` builds its graph by reading each
   installed dependency's `forge.toml` (`forge/lib/cmd_tree.ml`,
   `build_adjacency`). That needs `Project.load_from_dir` (name and `[deps]`
   from a TOML file; the stdlib has `Toml`) and `Project.dep_root_dir` (where
   a git, registry or path dependency is installed). Test both against the
   OCaml `Project` on the fixtures under `forge/test/`.
2. **A March `forge` binary** with a `main` that parses `tree [--cycles]` and
   `why [--explain] NAME` and prints what OCaml forge prints. Compare the two
   binaries' output on fixture projects.
3. **Hand over.** OCaml forge runs the March binary for those two commands.
   Decide how it is built and found: built by dune next to `forge.exe` is the
   simple choice. Running March source through the interpreter per call (as
   `forge notebook` does) is too slow for a command.
4. **Delete the OCaml side** of what moved: `deptree.ml`, `depgraph.ml`,
   `cmd_tree.ml`, and, once no OCaml code calls it, `lib/datalog` (move
   `theory.march` next to the March engine, and replace
   `forge/test/test_datalog_port.ml` with tests of the March engine alone).

After that the same four steps apply to the next command. Good candidates are
the ones that are mostly pure logic over files: `forge audit`, `forge search`.
