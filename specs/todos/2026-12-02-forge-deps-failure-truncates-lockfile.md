# A failed `forge deps` rewrites forge.lock without the packages it couldn't fetch

**Filed:** 2026-12-02. Measured on forgepm in `specs/plans/incremental-codegen-cas-baseline-4.md` §12.

On forgepm, `forge deps` cloned the git dependency, then failed to reach the registry
(`transport error fetching https://forgepm.org/api/v1/packages/bastion`) and exited with an error.
It still rewrote `forge.lock`: the three registry packages and the `[toolchain]` pin were gone,
leaving only the git package. A network failure must leave the lockfile as it was. Check: run
`forge deps` with the registry unreachable; `forge.lock` is byte-identical afterwards.
