# `forge watch`, `release tag` and `run --compiled` run in March

2026-12-30. From phases 1 and 5 of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge/march/cmd_watch.march`, `cmd_release.march` and the second half of
`cmd_run.march`. An app with a topology.toml still uses the OCaml code for all
three, because its build begins with the topology check.

Fixed, in both versions:

- **`forge watch test` did not notice an edited test.** It listed the files with
  the function a build uses, which leaves test files out. It watches every
  `.march` file under lib/, src/, test/ and config/ now.
- **`forge run --compiled` in a library** ran the closing line of the build
  (`checked 1 file(s) in ...`) as a shell command and failed with code 127. It
  says that a library has no program to run.

Only in the March version:

- Ctrl-C while a test or a program runs ends `forge watch`. The OCaml version
  reports a failure and goes on watching.
- a single file that is compiled and run leaves nothing in the temporary
  directory.

`forge phases` has not moved. It serves on 127.0.0.1 only. A port has to use
`HttpServer.bind_to` for that: `Socket.listen` listens on every address
(`specs/todos/2026-11-13-listen-address-parameter.md`).

Test: `forge/test/test_forge_march.ml`, "compiled runs, release tag and watch do
the same from both" and "Ctrl-C ends forge watch while a program runs".
