# `forge release build` in March

2026-12-31. Round 5e of `specs/plans/2026-12-30-forge-in-march-plan.md`, the last of phase 5 but for `cap inspect` and
`cap run`.

`forge/march/cmd_release_build.march` is a port of `build_here` in `forge/lib/cmd_release_build.ml`. forge runs it as
`forge-march release-build`, and does the work itself without the March program, or when the project has a topology.toml
and the toolchain has no `march topology-index`. The launcher's text stays in `forge/lib/release_launcher.ml` and is passed
as a file, so there is one copy of it.

Three bugs of the OCaml version, found on the way and fixed in both:

- `etc/topology.json` had no capabilities in the first release build of a project. The compiler derives them from
  `.forge/topology.json`, and it was asked before that file was written.
- `Cmd_deploy_hot.build_so_for` used `[hot-reload] target` when no `--target` was given. That is right for a patch, and
  wrong for the manifest of a program built for this machine. `build_so` (the patches) looks at it now, and
  `build_so_for` builds for the target it is given.
- `RELEASE` said the version of the `march` on `PATH`, also when the project pins another toolchain.

Tests: `test_release_build_agrees` in `forge/test/test_forge_march.ml` compares every file, its mode and the tarball's list
over 30 projects with a stand-in compiler. `test_release_build` builds, starts, asks and stops a real program with the
March version (it used the OCaml one before).
