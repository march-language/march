# REPL: faster first start on a new toolchain

**Logged:** 2026-11-30 · **Status:** done

## Problem

The first REPL start on a toolchain (and so the first Scroll notebook run with the
JIT) built two caches before evaluating anything: the runtime .so (one
`clang -shared -O2` over ~40 C files, compiled one after another) and the stdlib
prelude .so (one ~46 MB, ~1.1M-line `.ll` compiled at `-O1`). Measured on an M3 Max
under heavy load: ~26 s for the runtime, ~50 s for the prelude (of which clang -O1
was ~24 s; -O0 ~7 s on the same IR), 83–94 s in all.

## Change

- `bin/toolchain.ml`, `build_runtime_so`: compile each runtime source to an object
  in parallel (`MARCH_BUILD_JOBS`, default the CPU count) and link them with the same
  flags. The cache key (`flags_sig`) is unchanged. Runtime phase ~26 s → ~11 s.
- `lib/jit/repl_jit.ml`, `precompile_stdlib` cache miss: unless
  `MARCH_JIT_PRELUDE_SYNC=1`, compile the prelude at `-O0` into the session's tmp
  dir and load that, publish `.names`/`.types`, and start a detached `-O1` build that
  publishes the cached `.so` (a `.building` lock, stale after 10 minutes, keeps
  concurrent cold sessions from each starting one). Semantics are unchanged at
  `-O0`: the emitter turns tail calls into explicit loops (`tco_loop`), it does not
  rely on LLVM. Cold start measured at 44 s (load ~80–160) against 86–94 s before;
  the next start hits the optimized cache (2 s).
- `forge/lib/toolchain.ml`, `warm_up`: `forge toolchain install` and `use` run the
  toolchain's `march repl < /dev/null` detached with `MARCH_JIT_PRELUDE_SYNC=1`
  (log: `versions/<tag>/warmup.log`), so the first REPL afterwards starts warm.
  `MARCH_TOOLCHAIN_NO_WARMUP=1` skips it.

The JIT test harness sets `MARCH_JIT_PRELUDE_SYNC=1` for its shared HOME (the
cross-process prelude test inspects that cache); `test_repl_tiered_prelude` covers
the tiered path in its own HOME: a cold session evaluates, the optimized prelude
reaches the cache, and the next session evaluates against it.

Not addressed: the remaining cold-start time is mostly lowering and emitting the
stdlib to IR (~20–25 s under load), which is single-threaded.
