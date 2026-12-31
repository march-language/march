# The FFI step runs in March

2026-12-30. From phase 4 of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge/march/ffi.march` (`ForgeFfi`) ports `ffi_flags_full` and `ffi_query_flags`
from `cmd_build.ml`: the compiler flags for a project's `[[ffi]]` and
`[[ffi.rust]]` sections and for those of the dependencies it names. It runs
`cargo`.

A project with such a section used to have its dependencies checked and its
flags worked out in OCaml before `forge-march` started. The program does both
now for `run`, `test`, `interactive`, `bench`, `query` and `build`, right after
each other, so forge no longer hands it `--flags` or `--ffi-flags` for the first
four. Left in OCaml for `build`: JavaScript (the npm packages come in between)
and a missing entry file.

Test: `forge/test/test_forge_march.ml`, "C code and Rust crates give the compiler
the same flags from both".
