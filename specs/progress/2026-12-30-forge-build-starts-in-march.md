# `forge build` starts in March

2026-12-30. From `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge build` used to do the first half in OCaml and give `forge-march` the
flags that half produced. The first half is `forge/march/prepare.march`
(`ForgePrepare`) now: the `--frozen` check, forge.toml's `march` requirement,
installing a pinned toolchain that is missing, the forge.lock toolchain warning,
the preprocessors, the npm packages of a JavaScript build, and the protocol
baselines. `run` and `test` use the same module, so nothing of theirs runs in
OCaml either after the command line is read, except `run --compiled`.

Still OCaml, before `build` starts the program: looking for zig when the target
is another platform, and the check of topology.toml, which reads the project
with the compiler's parser.

Two things changed in the OCaml code to make the two equal:

- preprocessors run in the order of the file names. They ran in the order the
  disk listed the files, which differs between machines;
- the warning about a package.json that cannot be written names the file and
  no longer the system's reason.

A detail that is easy to break: a source file is preprocessed again when it is
newer than the result. `File.mtime` counts whole seconds, so for two files of the
same second the program asks `find -newer`, which compares the finer times.
Without that, an edit right after a build is missed.

Filed while reading the code: `specs/progress/2026-12-30-js-deps-overwrite-package-json.md`.

Test: `forge/test/test_forge_march.ml`, "what a build needs before its compile is
prepared the same from both".
