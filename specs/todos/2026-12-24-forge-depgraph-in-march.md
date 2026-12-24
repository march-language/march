# forge in March: ship `forge-march`, then delete the OCaml side of `tree` and `why`

The goal is a forge written largely in March, and later parts of the compiler.
Done so far (2026-12-24):

- the Datalog engine (`stdlib/datalog.march`);
- the tree and graph modules (`specs/progress/2026-12-24-forge-march-first-modules.md`);
- the manifest reader, the project loader and the two commands as a program
  (`specs/progress/2026-12-24-forge-march-tree-why-program.md`);
- the handover: forge runs that program for `forge tree` and `forge why` when
  it finds it (`specs/progress/2026-12-24-forge-march-handover.md`).

A forge built with `dune build` in this repository runs the March program. A
released forge does not, because nothing ships the program yet. What is left:

1. **Release archives** (`.github/workflows/build.yml`). Build
   `forge/bin/forge-march`, copy it to `_dist/libexec/forge-march` (forge
   already looks in `../libexec`), add it to the "both binaries" check and to
   the strip step. The Linux archives are static and are run in
   `alpine:3.21` and `debian:stable-slim` to prove it. A March program links
   libc and libm dynamically today, so this needs a static link for a
   compiled March program (a `march --compile` switch, or the musl leg
   building it) before the Linux archive can carry it.
2. **opam.** `opam install forge` builds package `forge` alone. The rule that
   builds `forge-march` needs the `march` binary, which is package `march`.
   Either make `forge` depend on `march` and install `forge-march` to
   `libexec`, or leave opam installs on the OCaml code.
3. **Delete the OCaml side** once 1 and 2 are decided: `deptree.ml`,
   `depgraph.ml`, `cmd_tree.ml`, the fallback in `March_program.run_or`, and,
   once no OCaml code calls it, `lib/datalog` (move `theory.march` next to
   the March engine, and replace `forge/test/test_datalog_port.ml` with tests
   of the March engine alone). `toml.ml` and `project.ml` stay until every
   command that reads a manifest has moved.
4. **Windows.** The dune rule is off there (`enabled_if`). Check whether a
   March program can be compiled on Windows at all before forge depends on
   one there.

The next commands to move, by the steps in `forge/march/README.md`: the ones
that are mostly logic over files the project loader already reads, such as
`forge licenses` and `forge audit`.
