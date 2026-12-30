# `forge run` (interpreted) and `forge compile` run in March

Two more commands of the build group, in `forge/march/cmd_run.march`
(`ForgeCmdRun`).

## `forge compile FILE`: moved whole

It reads no project: check the file, make `.forge/compile/`, run
`march --dump-phases --compile`, print where the output is.
`forge/bin/main.ml` hands it over with `March_program.run_or`.

## `forge run`: half moved

| Step | Where |
|---|---|
| `--grant` into `MARCH_GRANT`; is this a topology app; `--processes` and `--hot-reload` refusals; the topology check | OCaml |
| `--compiled`, with or without a file | OCaml, whole |
| For a named file: it exists and is not a directory. For the project: it loads and has an entry | OCaml (`Cmd_run.prepare_interpreted`), and again in March |
| Install the toolchain when missing, dependency preflight, FFI flags (may run cargo) | OCaml |
| Library path, grants file, shell prefix | March |
| The interpreter's command line, running it, the exit status | March |

`Cmd_run.context_of_project` is now `prepare_context` (the OCaml part)
followed by `Cmd_build.lib_path_env`; what it does is unchanged. With no
program, or `FORGE_MARCH_BIN=off`, the OCaml code does everything.

The interpreter runs with forge's own stdin, stdout and stderr
(`Process.run_inherit`), so a program that reads the terminal works as
before.

## What the test compares

`forge/test/test_forge_march.ml`, case 11; see `forge/march/README.md`,
"What the test covers".

Most trees run a stand-in `march` that records its arguments, the library
path and the grants file. A run of the real compiler costs seconds, and the
`forge` CI shard, which has 75 minutes, had already timed out once on the
`forge check` case for that reason.

## Two bugs found by reading the handover again

No test covered either; both do now.

- **The grant narrowed forge itself.** `forge run --grant IO.Console` sets
  `MARCH_GRANT` for everything it starts. `forge-march` is a March program,
  so it was refused `IO.Process` and panicked. A `MARCH_GRANT` in the
  environment did the same to every command already moved (`forge tree`).
  forge now passes it as `FORGE_MARCH_GRANT` and the program hands it to
  the interpreter only.
- **Ctrl-C left the child behind.** `Process.run_inherit` did not ignore
  SIGINT while it waited, as `system(3)` and OCaml's `Sys.command` do. forge
  returned at once and a server that was draining went on alone. Fixed in
  `runtime/march_runtime.c` (`inherit_sig_enter`) and in the interpreter;
  the child gets the default action in both.

## Deliberate breaks

36 single changes to `cmd_run.march`: 35 fail the test. One cannot be seen
(the status when `sh` itself cannot be started). Eight passed at first and
showed missing inputs, now added: a file name with a space, `--dump-phases`,
`[[ffi]]` flags, a dependency for development only, an entry for the
browser, an output directory that is not made.
