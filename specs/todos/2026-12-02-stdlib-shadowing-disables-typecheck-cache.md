# A library module named like a stdlib module replaces it, and turns off the stdlib typecheck cache

**Filed:** 2026-12-02; measured on forgepm (`specs/plans/incremental-codegen-cas-baseline-4.md`
§12, §13).

## What happens

When a module on `MARCH_LIB_PATH` has the same top-level name as a stdlib module, the driver
strips the stdlib copy so the library's is the only definition (by design: "defer to the external
version", `bin/main.ml`, where `extern_mod_names` is built). Because other stdlib modules were
typechecked against the stripped one, the cached stdlib environment would be unsound, so the
driver typechecks stdlib, dependencies and app from scratch (`no_shadowing`).

On forgepm's compile, the stripped stdlib modules are `Crypto`, `Html`, `Test` (bastion),
`Parser` (march_doc) and `Config` (forgepm's `config/`). Forge task modules (`mod Forge.Seed`) also
shadow the stdlib's `Forge` (a notebook helper, `stdlib/forge_nb.march`) wherever they're reached,
which is always under `march check`, since it lists every file.

## What it costs

2–4.5 s per compile on forgepm: typecheck took 11.4 s and 8.9 s from scratch, against 6.5–7.1 s
plus a 0.3 s cache load with the cache forced on in a scratch build. The remaining ~6.5 s is
typechecking forgepm and its dependencies, which happens either way. Forcing the cache on produced
errors the normal path doesn't (`HttpServer.fd is internal to the standard library` in bastion's
`depot_middleware`), confirming that reusing it as-is is unsound.

## Why it matters more than the time

Four of the five are accidental name clashes, not intended replacements, and one is dangerous:

- **`Crypto`.** Bastion's `Crypto` is an independent module ("calls stdlib builtins directly rather
  than aliasing the stdlib Crypto module"). Eleven stdlib modules call the stdlib's `Crypto`; in a
  program with bastion they bind to bastion's instead. Ten function names exist in both, with
  different contracts: the stdlib's `random_bytes` checks the `IO.Random` capability and returns
  `Result(Bytes, CapError)`; bastion's returns `Bytes`, built from UUIDs, with no check. Callers:
  `ml_kem`, `ml_dsa`, `net_kernel`, `node_cert`. `sha256` (called by `consistent_hash`, `merkle`,
  `node_identity`, `topology`) and `secure_compare` (`cluster_auth`) would silently switch
  implementation. `hmac` and `sha512` exist only in the stdlib's. forgepm works today only because
  it reaches none of those stdlib modules. A Bastion app that uses clustering gets type errors in
  stdlib code it didn't write, or a different implementation where the types happen to match.
- `Html`, `Test`, `Parser`, `Config`: no other stdlib module calls them, so replacing them changes
  nothing at run time, but still costs the cache.
- `Forge`: task modules extend a namespace (`Forge.Seed`); they don't mean to replace `Forge.add`.

## Direction (to decide)

1. **Rename the accidental clashes in the packages** (no compiler change): bastion's `Crypto`,
   `Html`, `Test` under `Bastion.`; march_doc's `Parser` under `MarchDoc.`; forgepm's `Config` under
   `Forgepm.`. Restores the cache for forgepm and removes the `Crypto` hazard.
2. **Make replacing a stdlib module explicit.** A library module that shares a stdlib module's
   name is an error unless its package declares the replacement (a `forge.toml` list or a module
   attribute), with a message naming both files and the rename. One release as a warning first.
   Declared replacements keep today's behaviour.
3. **Treat a nested `mod Forge.X` as extending `Forge`, not replacing it** (or move forge task
   modules to a namespace the stdlib doesn't use).
4. **Cache what is still sound.** When the replaced stdlib modules have no stdlib dependents (all of
   forgepm's except `Crypto`), a stdlib environment built without them is self-contained: build and
   cache it under the reduced stdlib's key instead of typechecking from scratch. With dependents,
   re-check only those dependents (later).

Related: the precompiled-stdlib plan's per-full-name collision rule (S4.1) is the type-level
version of the same problem; option 2 settles the module-level part first.
