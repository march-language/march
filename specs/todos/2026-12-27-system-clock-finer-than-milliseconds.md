# March has no clock finer than a millisecond

`System.now_ms` and `System.monotonic_time` both give whole milliseconds.
There is nothing finer: no microsecond or nanosecond builtin.

This keeps `forge bench` in OCaml. It times each benchmark with
`Unix.gettimeofday` and `--json` prints six digits:

```
{"name": "fib", "seconds": 0.013412, "ok": true}
```

A port to `forge/march/` would print `0.013000`. For a benchmark of a few
milliseconds that hides a change of 10% or more.

Wanted: `System.monotonic_ns() : Int` (63 bits hold about 146 years of
nanoseconds), from `clock_gettime(CLOCK_MONOTONIC)` in the C runtime,
`Unix.gettimeofday` or a monotonic clock in the interpreter, and
`performance.now()` on the JS target. Like `monotonic_time` it stays ambient
(no `needs`). The `compiler-builtin` skill lists the tables to change.

Then `forge/lib/cmd_bench.ml` can move by the steps in
`forge/march/README.md`: everything else it uses is ported
(`ForgeCmdBuild.compile_command`, `ForgeCheck.run_capturing_stderr`).
