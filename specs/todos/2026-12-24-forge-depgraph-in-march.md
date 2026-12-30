# forge in March: `forge-march` for opam installs, then delete the OCaml side of `tree` and `why`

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
  (`specs/progress/2026-12-25-forge-march-constraints-lockfile-toolchain.md`);
- the release archives carry `libexec/forge-march`
  (`specs/progress/2026-12-26-forge-march-in-release-archives.md`).

The OCaml Datalog engine and `forge/lib/depgraph.ml` are already gone
(`specs/progress/2026-12-24-datalog-ocaml-engine-removed.md`). So until 1 is
done, a forge from opam has no `forge tree --cycles` and no
`forge why --explain`: it prints that `forge-march` was not found. The plain
`forge tree` and `forge why PKG` still fall back to OCaml. What is left:

1. **opam.** `opam install forge` builds package `forge` alone. The rule that
   builds `forge-march` needs the `march` binary, which is package `march`.
   Either make `forge` depend on `march` and install `forge-march` to
   `libexec`, or leave opam installs on the OCaml code.
2. **Delete the rest of the OCaml side** once 1 is decided:
   `deptree.ml`, `cmd_tree.ml` and the fallback in `March_program.run_or`.
   `toml.ml` and `project.ml` stay until every command that reads a manifest
   has moved.
3. **Windows.** The dune rule is off there (`enabled_if`). Check whether a
   March program can be compiled on Windows at all before forge depends on
   one there.

`forge licenses`, `forge clean`, `forge version` and `forge init` have moved
and fall back to OCaml in the same way. So has `forge audit`, since 2026-12-27
(`specs/progress/2026-12-27-forge-audit-in-march.md`): the compiler prints the
`needs` a directory declares, and the audit also falls back to OCaml when the
project's toolchain is too old to do that.

Still OCaml in the audit: `gate_dependency_change` (what `forge add`,
`forge deps` and `forge outdated` run), `--laws` and `--release`. The gate
needs the registry client and a diff of two `forge.lock` files; the lockfile
reader is ported, the client is not.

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
