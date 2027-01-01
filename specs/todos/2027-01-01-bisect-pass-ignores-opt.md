# `march --opt 2 --bisect-pass FILE` bisects a dev build

`[P3]` 2027-01-01. A program that only fails with `--opt 2` or `--release` is reported as
"the default compiled build already matches the reference; nothing to bisect", although `--opt 2` was on the command line. Every
build of the bisection should get the optimisation level that was asked for.

Until then: run it by hand with `MARCH_DISABLE_PASS=<pass> march --compile --opt 2` for each name that
`lib/tir/pass_switch.ml` lists.

Seen with the program in `specs/progress/2027-01-01-erased-parameter-was-declared-nonnull.md`.
