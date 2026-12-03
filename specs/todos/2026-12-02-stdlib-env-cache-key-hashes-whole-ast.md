# Stdlib typecheck-env cache key marshals and hashes the whole stdlib AST

**Filed:** 2026-12-02. Step S1 of `specs/plans/precompiled-stdlib-plan.md`; measured in
`specs/plans/incremental-codegen-cas-baseline-4.md` §9.

`get_stdlib_tc_env` (`bin/main.ml`) computes its cache key as
`Digest.string (Marshal.to_string stdlib_decls [])` on every compile: 0.07–0.1 s on the
baseline-4 machine, before the cache is even read. Key it on what determines the stdlib decls
instead (the stdlib files' content digests, `for_js`, compiler identity), which the stdlib loader
already reads. Check: the env cache still misses when a stdlib file changes, and `--timings` shows
the time between `stdlib-load` and `typecheck` drop by the measured amount.
