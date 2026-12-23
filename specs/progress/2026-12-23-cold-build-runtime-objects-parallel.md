# Cold builds compile the runtime objects in parallel

**Done 2026-12-23.** Item R2 of the compiler-speed work
(`specs/plans/2026-12-21-compiler-speed-parallel-plan.md`).

## The regression

`scripts/compile-time-bench.sh --corpus forgepm --opt default`, scenario `cold` (fresh `HOME`,
fresh project directory), 4-core Linux x86-64: the `clang` stamp went from 20.5 s at `3d2ea5ac`
to 36.3 s at `20aa1e03` under `forge build` (23.0 s to 41.9 s under `forge test`). The stamp
after a warm edit did not move (14.9 s, 14.8 s).

## Cause

Commit `bc895e23` ("compile: plain --compile is a -O0 dev build; --release for -O2"). Before
it, `forge build` and `forge test` passed `--opt 0`, and `--opt N` applies to the cached
runtime objects too, so a cold dev build compiled the runtime at `-O0`. After it they pass no
level, and `runtime_opt` (`bin/main.ml`) compiles the cached runtime objects at `-O2`. That is
on purpose: the objects are built once per flag set, and dev programs should not run on an
`-O0` allocator and scheduler.

The cost: `Runtime_archive.ensure` (`lib/cas/runtime_archive.ml`) ran one
`clang -c <flags> <src> -o <obj>` per runtime source, 49 of them, one after another. Measured
with a `clang` wrapper on `PATH` that logs each invocation, small program, fresh `HOME` and cwd:

| runtime level | sum of the 49 compiles | slowest files |
|---|---|---|
| `-O0` | 4.1 s | `march_runtime.c` 0.50 s, `static.c` 0.27 s, `march_http.c` 0.22 s |
| `-O2` | 20.0 s | `march_runtime.c` 4.36 s, `static.c` 2.50 s, `pqc.c` 2.47 s, `march_extras.c` 1.32 s, `march_http.c` 0.99 s |

Cold `clang` stamp, three interleaved runs: 3.8 to 4.5 s at `bc895e23^` with `--opt 0` (what
forge passed then), 19.1 to 19.7 s at `bc895e23` with no level (what forge passes now). About
15.5 s more, which is the 16 s of the forgepm benchmark. At `bc895e23` with `--opt 0` it is
4.1 s again, and at its parent with no level 19.8 s, so the runtime's level is the whole
difference. The other suspects did not contribute: the unwinding define and the runtime
sources added in the range leave a cold `--opt 0` build of today's tree at 4.2 s, and the
runtime is compiled once, not in two variants.

## Fix

The `-O2` runtime stays. `Runtime_archive.ensure` now compiles the missing sources with a
bounded pool of processes (`run_pool`): one clang per CPU, or `MARCH_BUILD_JOBS=N` (the switch
`bin/toolchain.ml`'s `parallel_jobs` already reads for the REPL's runtime `.so`). The slowest
files start first (`largest_first`: by size, with mimalloc's `static.c`, a 1 KB file of
`#include`s, named in `slow_first`). Nothing else moved: the same command per source, the
same flags, the same cache key, the same temp directory and per-object rename. After a failed
compile no new one starts, the running ones are waited for, and `ensure` returns the same
`Error` naming the failed command, so the driver falls back to the single-command build as
before. The pool reaps its own pids with `waitpid`, never `wait`.

## Measured

Small program, fresh `HOME` and cwd for every run, 4 cores, `clang` stamp, before and after
interleaved:

| build | before | after |
|---|---|---|
| default (runtime `-O2`), 4 runs | 20.20, 20.29, 19.74, 19.66 s | 7.01, 7.06, 6.76, 7.06 s |
| `--release` | 20.76 s | 7.53 s |
| `--opt 0` | 4.22 s | 1.25 s |
| default, `MARCH_BUILD_JOBS=1` | | 20.80 s |

Warm, after an edit to the program: 0.09 to 0.11 s before and after (three edits a side).

48 of the 49 objects are byte-identical between the serial and the parallel build. `static.o`
(mimalloc) differs, and it differs just the same between two serial builds of the unchanged
compiler, so that is not this change; the linked binary differs with it.

The lower bound on 4 cores is the 20 s of CPU over 4, so 5 s, plus the link. More than that
needs less work, not more workers: for example shipping prebuilt runtime objects with the
toolchain. Not done here.

## Tests

`test/test_cas.ml`, group `runtime_archive`: the pool runs every command, reports the failed
one and starts nothing after it at `jobs:1`, really runs `jobs` at once (each command waits to
see the others' marker files), never exceeds the bound; `largest_first`'s order; and `ensure`
end to end with a fake compiler (objects returned in source order, one compile per source,
none on the second call, `Error` on a failed compile).
