# `march --opt 2 --bisect-pass FILE` bisects a dev build

`[P3]` 2027-01-01. A program that only fails with `--opt 2` or `--release` is reported as
"the default compiled build already matches the reference; nothing to bisect", although `--opt 2` was on the command line. Every
build of the bisection should get the optimisation level that was asked for.

Until then: run it by hand with `MARCH_DISABLE_PASS=<pass> march --compile --opt 2` for each name that
`lib/tir/pass_switch.ml` lists.

Seen with the program in `specs/progress/2027-01-01-erased-parameter-was-declared-nonnull.md`.

## Fixed 2027-01-02

`--opt N` and `--release` given with `--bisect-pass` go to every build of the bisection, and into the command
it prints to reproduce the result. The interpreted reference does not get them.

Test: `test/bisect_pass_opt.sh`, which puts a `clang` of its own on `PATH` and notes the level of each command.
