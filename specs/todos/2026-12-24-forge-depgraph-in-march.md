# forge in March: ship `forge-march`, then delete the OCaml side of `tree` and `why`

The goal is a forge written largely in March, and later parts of the compiler.
Done so far (2026-12-24):

- the Datalog engine (`stdlib/datalog.march`);
- the tree and graph modules (`specs/progress/2026-12-24-forge-march-first-modules.md`);
- the manifest reader, the project loader and the two commands as a program
  (`specs/progress/2026-12-24-forge-march-tree-why-program.md`);
- the handover: forge runs that program for `forge tree` and `forge why` when
  it finds it (`specs/progress/2026-12-24-forge-march-handover.md`);
- `forge licenses` (`specs/progress/2026-12-24-forge-march-licenses.md`);
- `forge clean` (`specs/progress/2026-12-24-forge-march-clean.md`);
- `forge version` and `forge init`, with the semver module
  (`specs/progress/2026-12-25-forge-march-version-init.md`);
- version constraints, the lockfile, and `forge toolchain list`, `which`,
  `pin` and `uninstall`
  (`specs/progress/2026-12-25-forge-march-constraints-lockfile-toolchain.md`).

A forge built with `dune build` in this repository runs the March program. A
released forge does not, because nothing ships the program yet.

The OCaml Datalog engine and `forge/lib/depgraph.ml` are already gone
(`specs/progress/2026-12-24-datalog-ocaml-engine-removed.md`). So until 1 and
2 are done, a released forge has no `forge tree --cycles` and no
`forge why --explain`: it prints that `forge-march` was not found. The plain
`forge tree` and `forge why PKG` still fall back to OCaml. That makes shipping
the program the next step, not an optional one. What is left:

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
3. **Delete the rest of the OCaml side** once 1 and 2 are decided:
   `deptree.ml`, `cmd_tree.ml` and the fallback in `March_program.run_or`.
   `toml.ml` and `project.ml` stay until every command that reads a manifest
   has moved.
4. **Windows.** The dune rule is off there (`enabled_if`). Check whether a
   March program can be compiled on Windows at all before forge depends on
   one there.

`forge licenses`, `forge clean`, `forge version` and `forge init` have moved
and fall back to OCaml in the same way. `forge audit` waits for a way to read
`needs` declarations from March source
(`2026-12-24-forge-audit-needs-march-parser.md`).

The next commands to move, by the steps in `forge/march/README.md`: the ones
that are mostly logic over files the project loader already reads. The
version constraints, the lockfile and the whole project loader are ported
(`specs/progress/2026-12-25-forge-march-project-loader.md`), and `forge new`
has moved (`specs/progress/2026-12-25-forge-march-new.md`). The build
commands wait for four stdlib additions
(`2026-12-25-stdlib-for-forge-build-commands.md`). So what is left
before `forge build` can move is `Cmd_build.lib_path_env` (the library path,
the grants file, the toolchain prefix) and running `march`. The commands that
read a lockfile come first: `forge outdated` (it also needs the registry
client, which is already a March program that forge compiles) and the gate
in `forge add`.
