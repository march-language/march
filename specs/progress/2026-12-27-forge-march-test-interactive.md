# `forge test` and `forge interactive` run through the March program

`forge/march/cmd_test.march` (`ForgeCmdTest`) ports `forge/lib/cmd_test.ml`,
and `cmd_interactive.march` (`ForgeCmdInteractive`) ports
`cmd_interactive.ml`.

| Step | Where |
|---|---|
| Preprocessors, dependency preflight, FFI flags (may run cargo) | OCaml (`prepare`) |
| Which test files; staging a selection of them | March |
| Library path, grants, toolchain | March |
| The compiled run, the interpreted run, the REPL | March |
| `--reflection-parity`, the lemma tests | March |
| `--affected`: the choice, the run, the record (`cmd_affected.march`) | March, in the same process |
| `--upgrade-from` | OCaml, not moved |

The error comes back through `--error-file`, as for `forge build`:
`forge watch test` and a workspace run go on after a failure.

`MARCH_GRANT` is put back on every command that runs the person's code.

## Bugs found in the OCaml code, and fixed there too

- `forge test` did not quote MARCH_LIB_PATH, so in a directory with a space
  in its path every run ended with `not found` (exit 127).
  `forge audit --laws` had the same fault.
- `forge test --skip-properties` dropped the flag unless files were named.
- A dangling link under `lib/` or `src/` ended `forge test` with an uncaught
  `Sys_error`, after the tests had passed. `forge lint` and the
  preprocessors' file search did the same.

## Order of errors

The FFI step now runs before the grants are worked out, in both versions, so
that the handover changes nothing. A project where both fail reports the FFI
error first.

## What the test compares

`forge/test/test_forge_march.ml`, case 14 in `forge/march/README.md`. The
REPL was also driven by hand in a real terminal: the last screen was the same
from both.

## Deliberate breaks

69 single changes to the two modules: 68 fail the test. The last one cannot
be seen: without the check that a staged link is already there, making it
again fails and changes nothing.

Three passed at first and showed gaps, now closed: a helper that is a
dangling link, and a `test/` that is itself a link.

`--affected` landed on `main` while this was open. `run_affected` had eight
breaks of its own against `test_affected.ml`: six fail it. The other two do
not change which tests run: not removing the last run's results file first,
and starting the test program with an empty list when no test was chosen.

## Not moved

`forge bench` (`specs/todos/2026-12-27-system-clock-finer-than-milliseconds.md`)
and `forge lint` (`specs/todos/2026-12-27-forge-lint-in-march.md`).
