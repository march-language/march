# `System.monotonic_ns`, and `forge bench` through the March program

## The clock

March's clocks gave whole milliseconds, and `forge bench --json` prints
microseconds, so a port would have made its numbers coarser.

`System.monotonic_ns() : Int` is nanoseconds since the process started,
through the builtin `sys_uptime_ns`. It is ambient like `sys_uptime_ms` (no
`needs`), and `cap pure` and `cap deterministic` ban it.

| Target | Clock | Step |
|---|---|---|
| Compiled | `clock_gettime(CLOCK_MONOTONIC)` | nanoseconds |
| Interpreter | `Unix.gettimeofday`, held so that it never goes back | about a microsecond |
| wasm in a browser | the host's `now_ms` | a millisecond |
| JS | not available: a compile error, as for `sys_uptime_ms` | |

In the C runtime `march_sys_uptime_ms` is now the same reading divided by a
million, so the two always agree.

The tests do not hold the entry in `lib/tir/purity.ml`: with it removed the
new test still passes, because no pass merges two such calls today.

## `forge bench`

`forge/march/cmd_bench.march` (`ForgeCmdBench`) ports
`forge/lib/cmd_bench.ml`. The dependency preflight and the FFI step stay in
OCaml (`Cmd_bench.prepare`), as for `forge test`.

A `bench` that is a file, not a directory, ended OCaml forge with an uncaught
`Sys_error`. Both versions now say that there are no benchmarks.

A time that is exactly half way between two decimals may be rounded
differently: OCaml rounds the nearest float, March the exact number. The
difference is one microsecond in the JSON, one millisecond in the table.

What the test compares: `forge/march/README.md`, case 15.

## Filed

- `specs/todos/2026-12-28-bench-json-mixed-with-program-output.md`
- `specs/progress/2026-12-28-missing-record-field-not-named.md`

## Deliberate breaks

30 single changes to `cmd_bench.march`; all fail the test. One passed at
first: not subtracting the start time. The test now also requires a quick
program that runs after a slow one to report less.
