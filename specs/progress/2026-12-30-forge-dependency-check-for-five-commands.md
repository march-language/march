# `build`, `run`, `test`, `interactive` and `bench` check dependencies in March

2026-12-30. Round 2b of `specs/plans/2026-12-30-forge-in-march-plan.md`.

The five commands use `ForgeDepsCheck`, as `forge check` does. forge no longer
hashes the packages before it starts `forge-march`; the program does it, at
the same place in the command, with the same dependencies (a release build
without the development ones, `test` with the test ones).

- `forge-march --check-deps FILE COMMAND` asks for the check. It replaces the
  two options `check` had for a day.
- `March_program.deps` says on the OCaml side who checks, and
  `March_program.run_checked` does the one case that comes back, a package to
  download.
- A project with an FFI step, a JavaScript build, and an app without an entry
  file are still checked in OCaml first: each does or reports something in
  between that needs the dependencies.

Test: `forge/test/test_forge_march.ml`, "build, run, test, interactive and
bench check dependencies the same from both": 16 setups, 7 forms of the
command, online and offline, comparing stdout, stderr, status, the calls to
the compiler, every file of the project and the whole package cache.
