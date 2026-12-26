# `forge build` compiles through the March program

`forge/march/cmd_build.march` (`ForgeCmdBuild`) ports the last part of
`Cmd_build.build`.

| Step | Where |
|---|---|
| Topology, `--frozen`, `march = ...`, toolchain install and drift, preprocessors, dependency preflight | OCaml |
| FFI flags (may run cargo), npm packages, protocol flags | OCaml |
| Library path, grants, compiler flags, output name | March |
| Compile into a staging directory, beside the check of every other file; stop it when the check fails | March |
| Move the result into place, summary line, islands | March |

When the FFI or npm step fails, OCaml still runs the check itself and
reports, as before.

## The result is a value

`Cmd_build.build` has eight callers. `forge watch` and a workspace build go
on after a failure, so the program must not decide that forge exits. It
writes its error into `--error-file` and `March_program.run_result` gives
the caller an `Error`. A program that breaks off without writing one is an
error too.

## Ctrl-C

When Ctrl-C ends the program, `March_program.spawn` ends forge with the same
signal, after putting its own handlers back. Without that, `forge watch`
would have taken it for a failed build and gone on.

## Difference

When a built file cannot be moved into place, the message names the file but
not the reason.

## What the test compares

`forge/test/test_forge_march.ml`, case 12; see `forge/march/README.md`.

## Deliberate breaks

55 single changes to `cmd_build.march`: 53 fail the test. Two cannot be
seen: the warnings of a dependency's manifest (forge has printed them by
then), and the second of the two signals that stop a compile (needed only
where `sh` replaces itself with the compiler).

Five passed at first and showed gaps, now closed: a failed compile that
leaves part of its output, a compiler that is not stopped, a summary time
that is nonsense, and a target named exactly `wasm`.

## Seen, not changed

Stopping a compile ends the compiler but not what the compiler started
(clang). Both implementations do this; the clang ends by itself.
