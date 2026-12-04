# Stdlib typecheck-env cache key marshals and hashes the whole stdlib AST

**Filed:** 2026-12-02. Step S1 of `specs/plans/precompiled-stdlib-plan.md`; measured in
`specs/plans/incremental-codegen-cas-baseline-4.md` §9.

`get_stdlib_tc_env` (`bin/main.ml`) computes its cache key as
`Digest.string (Marshal.to_string stdlib_decls [])` on every compile: 0.07–0.1 s on the
baseline-4 machine, before the cache is even read. Key it on what determines the stdlib decls
instead (the stdlib files' content digests, `for_js`, compiler identity), which the stdlib loader
already reads. Check: the env cache still misses when a stdlib file changes, and `--timings` shows
the time between `stdlib-load` and `typecheck` drop by the measured amount.

## Fixed (2026-12-03)

Phase 0, item 5 of `specs/plans/incremental-compiler-plan.md`.

`Toolchain.load_stdlib` now records its result with what determines it
(`last_stdlib_load`: the stdlib directory, the content digest of its files it
already computes for the AST cache, and `for_js`; the compiler build is fixed
per process and already in the cache filename). `get_stdlib_tc_env` keys on
`Toolchain.stdlib_decls_identity decls`: that identity plus the positions of the
loaded declarations missing from `decls`, after checking element by element (by
physical identity, in order) that `decls` is the last load or a filtering of it
(the callers drop shadowed modules, though today none reaches the cache with a
filtered list). Anything else falls back to the Marshal digest, so a list that
did not come from the loader is still keyed on its content.

Tests (`test/test_tcenv_cli_cache.ml`, "env cache key follows the stdlib
source"): on a copy of the stdlib, a second run reuses the env blob (also when
it reads the parsed AST from its own cache instead of parsing), and appending a
comment to `list.march` makes the next run miss and write a second blob. The
test goes red when the key leaves out the source digest.
