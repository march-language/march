# `march check` re-parses the whole library path once per file (104 s of 125 s on forgepm)

**Filed:** 2026-12-02. Measured on forgepm in `specs/plans/incremental-codegen-cas-baseline-4.md` §12.

`run_check_cmd` (`bin/main.ml`) calls `resolve_imports` once per listed file. Each call
auto-discovers and parses every `.march` file on `MARCH_LIB_PATH`, and the duplicate modules are
only dropped afterwards (the comment above the dedup says so). `forge build` and `forge check`
pass every file in `lib/`, so on forgepm (84 files, four dependencies) parsing and import
resolution take 104 s of a 125 s check; one file takes 0.95 s. Check time grows by ~1.2 s per file.

Fix: resolve imports once for the whole file set (or share one parse cache, keyed by path and
content, across the calls), keeping the per-file `user_files` bookkeeping. Check: same
diagnostics on forgepm and on `forge check` over the repo's projects; check time close to the
one-file time plus the typecheck of the extra files.

**Plan:** `specs/plans/2026-12-02-check-resolver-cache-plan.md` (per-file caches in the resolver,
keyed on content; output unchanged by design).
