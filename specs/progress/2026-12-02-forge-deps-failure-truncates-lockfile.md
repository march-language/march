# A failed `forge deps` rewrites forge.lock without the packages it couldn't fetch

**Filed:** 2026-12-02. Measured on forgepm in `specs/plans/incremental-codegen-cas-baseline-4.md` §12.

On forgepm, `forge deps` cloned the git dependency, then failed to reach the registry
(`transport error fetching https://forgepm.org/api/v1/packages/bastion`) and exited with an error.
It still rewrote `forge.lock`: the three registry packages and the `[toolchain]` pin were gone,
leaving only the git package. A network failure must leave the lockfile as it was. Check: run
`forge deps` with the registry unreachable; `forge.lock` is byte-identical afterwards.

## Fixed (2026-12-13)

`Cmd_deps.run` (forge/lib/cmd_deps.ml) wrote forge.lock from the entries it had collected
whether or not any dependency failed. It now writes only when every dependency resolved; on
an error the old lock stays byte-for-byte, and the error ends "forge.lock was left as it was."

Besides the lost packages and `[toolchain]` pin, the old write also stamped the new
manifest hash, so the next `forge deps` saw no drift from forge.toml.

Test: `forge deps / a failure keeps forge.lock` in forge/test/test_add_cap_gate.ml. It adds a
path dependency that does not exist (an offline stand-in for an unreachable registry) and
checks the lock is unchanged. On the old code the lock's manifest hash changes and the test
fails.
