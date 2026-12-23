# `[P2]` The stdlib doctest step typechecks the whole stdlib once per example program

`scripts/check-stdlib-doctests.py` runs each fenced example program with its own temporary
directory as both cwd and `HOME` (`run_program`). So each of the 150 programs starts with no
`~/.cache/march` and typechecks the whole stdlib again: about 4.5 s of a 6.5 s run on a 4-core
container (2026-12-23). In CI
the phase took 309 s before PR #1639, 522 s after it, and 349 s once the postcondition gate was
fixed (`specs/progress/2026-12-23-postcondition-gate-rescans.md`); it is the larger half of the
step.

The separate `HOME` is there so one example cannot see another's files or cache entries. The
stdlib type-environment cache is keyed by the compiler's identity and the stdlib's content, so
it could be shared safely.

Idea: warm one cache directory first (`march warm-cache`, or the first program), then give each
program a private `HOME` that starts with a copy of (or a symlink to) that `.cache/march`. Check
that the cached spans do not make a diagnostic print another program's path, and that two
programs writing the same cache entry at once is safe (writers stage through a temp file and
rename).

Expected gain: about 3 s x 150 programs / 4 workers, roughly 2 minutes of the step.
