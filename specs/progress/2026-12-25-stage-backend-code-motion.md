# The back end of `compile` moves to `bin/stage_backend.ml` (2026-12-25)

Package B5, PR 1 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`
(§9.2). Code motion only: no behaviour changes. It is the lift August's
decomposition left out as task A5, because no oracle reached that region
(`specs/progress/2026-08-27-main-ml-target-a-decomposition.md`). The object
store (B5, PR 2) changes this region next, so it needed a home and a guard
first.

## What moved

`bin/main.ml` 9,634 lines to 8,023; new `bin/stage_backend.ml`, 1,634 lines.

- **`Stage_backend.run`**: everything `compile` did after a post-TIR cache
  miss, word for word (only the indentation changed): LLVM emission (one unit
  or `MARCH_UNITS` units), the HCR metadata and shell identity table, the IR
  files, the WASM build, the native build (runtime sources or cached runtime
  objects, the flags, the unit compiles, the link), `--static` verification,
  and storing the binary under the post-TIR and source-level keys.
- **36 helpers it reads**, which the cache-key code in `bin/main.ml` also
  reads: `sanitize_mode`, `sanitize_clang_flag`, the sanitizer probe,
  `native_cc`, `parse_target`, `effective_opt`, `runtime_opt`, the units
  switches (`units_request`, `default_units`, `effective_units`, `units_jobs`,
  `units_emit_jobs`, `units_fork_map`, `run_unit_compiles`), `finish_ir`, the
  host probes and the OpenSSL, zstd and brotli probes with
  `check_codecs_available`. `bin/main.ml` opens `Stage_backend`, so every
  other use of them reads as before.

`run` takes `compile`'s own values as labelled arguments under the names they
have in `compile` (the TIR, the target, the hash tables, the output paths, the
two cache keys and stores), and six `bin/main.ml` helpers the stage still
calls (`hr_config`, `shell_linker_flag`, `own_caps_of_this_module`,
`stdlib_span_files`, `replay_log`, `depend_store`). Passing them keeps the
moved text unchanged; they become real inputs when their owners move.

Stays in `compile`, as the plan lists: the post-TIR key block and the cache
lookup, the hot-reload manifest and sidecars, the JS arm and the
`--emit-llvm`-only arm (it emits with the same calls and writes files; it runs
no clang).

## The guard: `scripts/backend-oracle.sh`

Records what a real `--compile` does, for every `bench/*.march` and
`test/native/*.march`, and compares two compilers on it:

- the compiler's exit status and stderr under `MARCH_ECHO_CC=1`: every clang
  command, unit compiles and link, in order. Paths and the process id are
  replaced; nothing else is;
- the same for a second build in the same directory (warm CAS: a cache hit);
- the built program's exit status and stdout.

Eight build modes, each from an empty private `HOME`, so the first program of
each mode compiles the C runtime (a cold runtime-object cache) and the rest
see a warm one:

| mode | build | corpus |
|---|---|---|
| `dev` | default dev build | `bench/` and `test/native/` |
| `units` | `MARCH_UNITS=4` (every program crosses the split path) | both |
| `release` | `--opt 2` | `bench/` and every fourth `test/native/` program |
| `hot` | `--hot-reload Oracle` | the same |
| `san` | `MARCH_SANITIZE=1` | `bench/` |
| `so` | `--compile-so --hot-reload Oracle` (a patch; built, not run) | `bench/` |
| `dbg` | `--debug-info` | `bench/` |
| `rct` | `--rc-trace` | `bench/` |

A program whose output differs between two runs of the baseline binary is
compared on its build only (`run=status`), as is one that runs past the 5 s
limit (`run=build`); the manifest says which, and the check follows it.

Two things in the output cannot be compared as text, and the script says why:

- The directory of the cached runtime objects is named by a key that includes
  the `march` executable's own digest, so it differs between any two
  compilers. It is replaced in the logs, and the objects in it are compared
  by name and content instead (one manifest line per mode). That is also the
  only view of the flags the runtime is compiled under, which are not echoed.
- Two objects are left out of that comparison: mimalloc's `static.o`, which
  holds its own compile time (`__TIME__` in
  `third_party/mimalloc/src/options.c`; two compiles of it never match), and
  every `--debug-info` object, which records the directory it was compiled in
  (that directory is the cache key). For `dbg` the object names are compared.

`MARCH_BACKEND_ORACLE_RESUME=1` continues an interrupted run.

## Results (4-core Linux x86-64, clang 18, z3 4.8.12)

The old compiler is `main` at `f32cc846`, saved before the move; the new one
is this change. Both read the same stdlib and runtime copies.

**All eight modes on six programs** (`--corpus bench --only
'fib|list_ops|binary_trees|tree_transform'`: 48 builds, 40 with output
compared):

| compiler | verdict |
|---|---|
| this change | `BACK END IDENTICAL: 48 builds` |
| perturbed: `-fwrapv` dropped from the unit compile command | `BACK END DIFFERS: 6 of 48`, the six `units` builds, in the command lines |
| perturbed: the unit objects reversed on the link line | `BACK END DIFFERS: 6 of 48`, the six `units` builds, in the link line |

The second perturbed compiler also skipped storing the binary under the
post-TIR key in `units` builds. The guard did not see that: the second build
of a program is served by the source-level entry, which was still written. A
post-TIR hit needs a changed source with the same TIR (a comment edit), which
the guard does not make; `test/test_post_tir_cache.ml` does.

**The whole corpus**: `dev` and `units` over all 629 programs of `bench/` and
`test/native/`, `release` and `hot` over 212, the other four modes over the 73
of `bench/`. 1,974 builds a side, 1,810 of them built (the rest are fixtures
that do not compile alone), 1,532 with program output compared. About three
hours a side on this machine with other work running.

    BACK END IDENTICAL: 1974 builds (1810 built, 1532 with output compared)
      over modes [dev units release hot san so dbg rct]
      9 builds differed in the parallel sweep and are identical when rebuilt
      alone with both compilers

The runtime objects of every mode are the same, by name and content.

### The nine, and what the first full check taught the script

The first full check reported 37 builds different. None was a difference
between the compilers; each was something the script did not yet allow for:

- **28: clang's temporary object name.** A program that does not link alone
  (an FFI fixture without its C file) fails in the linker, whose message names
  `/tmp/prog-<6 hex>.o`. Now replaced.
- **The runtime-object lines of three modes.** A mode can hold two sets of
  runtime objects (programs with cleanup pads compile the runtime with one
  more `-D`), and the sets were hashed in directory order, which is key
  order. Now sorted by name and content.
- **9: the sweep is parallel and shares one `HOME` per mode.** Of two
  programs with the same TIR the second is a cache hit, whichever that is; a
  program near the 5 s limit passes it under load; a benchmark that prints
  timings agreed with itself twice and then did not. With
  `MARCH_ORACLE_BASE_EXE` set to the old compiler, a check now rebuilds each
  differing build with both compilers, serially, each from an empty `HOME`
  holding only that compiler's runtime objects, and reports what still
  differs. Nothing did.

## Not covered

- The WASM arm and a cross build (`--target`, `zig cc`): no wasi-sdk or `zig`
  on the machine. Their text moved with the rest and compiles; no run compares
  them.
- `--static` and `--cap-sandbox` builds: not among the guard's modes.
- macOS (`ld64`, the Darwin flag arms): CI's macOS jobs only.
