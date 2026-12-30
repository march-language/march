# `forge add NAME` adds a registry package

Logged and done 2026-12-30 (found while testing the `forge add` warning).

`forge add conduit` wrote `version = "*"`, which the resolver rejects, so it installed nothing,
exited 0 and left a `forge.toml` that `forge deps` refused.

**What landed** (`forge/lib/cmd_add.ml`).

- It asks the registry for the newest release that is not retired and writes `~> X.Y` for it. Below
  1.0 that stays within the minor version (`~> 0.4`). When there are only pre-releases it writes the
  newest one in full (`~> 1.0.0-beta.2`), since an ordinary requirement does not select one.
- An unknown package, or one with no usable release, is refused before `forge.toml` is touched.
- When the install fails, for any kind of dependency, `forge.toml` and `forge.lock` are put back and
  the command exits 1. It used to keep the entry and exit 0.

`"*"` is still not a constraint: any release would let a later `forge deps` cross a breaking one.

**Tests.** `forge/test/test_outdated.ml`, "forge add from the registry". Also run by hand against
forgepm.org with `conduit` and `depot`.

**Found on the way, still open.** `specs/todos/2026-12-30-forge-add-force-duplicates.md` and
`specs/todos/2026-12-30-registry-dep-without-version.md`.
