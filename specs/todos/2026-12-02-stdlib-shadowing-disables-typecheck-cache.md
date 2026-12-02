# A library module named like a stdlib module turns off the stdlib typecheck cache

**Filed:** 2026-12-02. Measured on forgepm in `specs/plans/incremental-codegen-cas-baseline-4.md` §12.

When a module on `MARCH_LIB_PATH` has the same name as a stdlib module, the driver strips the
stdlib copy and, because the cached stdlib environment would then be unsound, typechecks stdlib,
dependencies and app from scratch (`no_shadowing`, `bin/main.ml`). forgepm hits this through
`Forge` (forge task modules in bastion, conduit and forgepm itself; stdlib `forge_nb.march`),
`Html`, `Test`, `Crypto` (bastion), `Parser` (march_doc) and `Config` (forgepm's
`config/`). So every app with forge tasks, or using Bastion, pays a from-scratch stdlib typecheck
on every compile and every check.

Two questions, the second one first:
1. Is the shadowing intended? A dependency's `Crypto` or `Html` silently replacing the stdlib's
   for the whole program looks like an accident of naming. The `Forge` case is a convention
   (task modules live under `Forge`), so it shouldn't count as shadowing at all.
2. Make the cached environment survive shadowing: build it per set of shadowed modules (the key
   already changes with the stdlib decls), or layer it so only the shadowed modules and what
   depends on them are re-checked.

Check: `--timings` on forgepm's compile shows the cached env being loaded.
