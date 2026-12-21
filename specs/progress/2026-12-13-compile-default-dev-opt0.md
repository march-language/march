# `march --compile` defaults to an -O0 dev build; `--release` for -O2

**Done 2026-12-13, landed 2026-12-21.** Step one of the dev-mode idea (fast edit loop, as V does with tcc for dev
builds); the larger plan is `specs/todos/2026-12-02-incremental-compiler-sub-second-edits.md`.

**Measured before the change** (warm cache, one literal edited, `bench/dataframe_bench.march`):
3.8 s at the old default `-O2`, 2.1 s at `-O0`. clang was 2.45 s of the `-O2` build and
0.74 s (0.56 codegen + 0.18 link) of the `-O0` one. `bench/fib.march` was 0.71 s either way.

**What changed** (`bin/main.ml`):
- `effective_opt`: `--opt N` if given, else 2 under the new `--release`, else 0.
- `runtime_opt`: the cached runtime objects (`Runtime_archive.ensure`) compile at `--opt N`
  if given, else at least 2. They are built once per flag set, so an -O0 runtime would only
  slow dev programs down. Runtime sources compiled on the link line (cross targets,
  `--compile-so`, event-loop builds, `MARCH_NO_RUNTIME_CACHE`) still follow `effective_opt`.
- CAS key: `opt_cas_tag` is `O<n>` when program and runtime agree (every explicit `--opt` and
  every `--release` build, so their keys are unchanged) and `O0-rtO2` for a default build.
  The `--no-opt` key now carries the clang level too (`no-opt-O<n>`); before, `--no-opt`
  builds at different `--opt` levels shared one key.
- `test/test_oracle.ml` compiles with `--release`, so the interpreter-vs-compiled oracle
  keeps checking the -O2 backend. Every other harness that runs a plain `--compile` now
  exercises -O0, the level `forge build` (dev) has always used.

**forge** (`forge/lib/cmd_build.ml` `compile_flags`, `forge/lib/cmd_test.ml`): dev builds
and `forge test` passed `--opt 0`, which made the runtime -O0 too. They now pass no level,
so they get the default dev build; `--release` still passes `--opt 2`, which every compiler
understands. Against a compiler older than this change, no level means -O2: a slower
build of the same program, never a broken one. Wasm islands keep `--opt 0` (no cached
runtime objects on that target, nothing to gain).

**Compile-time target and gate** (2026-12-14): `specs/benchmarks.md`, "Compile time". The
target (a small program's leaf edit in at most 1 s of CPU, default build) is measured by
`scripts/compile-time-bench.sh --opt default --corpus small --check-target` and is missed
today (1.5 s; open item `specs/todos/2026-12-14-small-program-compile-target.md`). CI gates
the deterministic parts in `test/test_bench_gate.ml`, group `compile-budget`: the default
and `--release` clang levels, and an LLVM IR budget for six small benchmarks. Shown to go
red by lowering fib's function budget below its 10.

**Added when landing (2026-12-21):**
- `compile-budget` also checks that an explicit `--opt N` wins over `--release` and over the
  default (`--opt 2`, `--opt 3`, `--release --opt 1`, `--opt 0 --release`).
- `test/test_march_query.ml` checks that `--release` and `--opt 2` key as `O2`, the tag a
  plain `--compile` had before: a release build is the same build under the same key.
- `bench/run_island_perf.sh` was the one benchmark script that compiled with no level; it
  now passes `--opt 2`. Every other bench and perf script already did.
- Open: `specs/todos/2026-12-21-dev-build-uncached-runtime-is-o0.md` (the uncached-runtime
  paths listed above still compile the runtime at `-O0` in a dev build).
- Coverage note: the native tests that run a plain `--compile` (`test/dune` rules, the
  `test/*.sh` scripts, `scripts/two-node.sh`, the sanitizer sweeps) now exercise clang
  `-O0`. The `-O2` back end is checked by `test/test_oracle.ml` (`--release`), the bench
  gate (`--opt 2`) and `forge build --release`.
