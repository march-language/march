# `forge deps` warns about requirements it did not meet

Logged 2026-12-29 (found while building the `forge outdated` report), done 2026-12-30.

When two packages ask for the same registry dependency, `forge deps` keeps the first requirement
it meets (`dedup` in `forge/lib/cmd_deps.ml`, "nearest-wins") and dropped the others silently. With
`forge.toml` asking for `depot = "0.9.1"` and `bastion 0.9.0` for `depot = "0.4.1"`, it installed
depot 0.9.1 and said nothing.

**What landed.** After an install, `forge deps`, `forge deps --offline` and `forge add` print a
warning on stderr for each requirement that the installed version does not meet, with the way to
the package that asks. It is the `clash` rule of `forge/march/outdated.march`
(`ForgeOutdated.warn_clashes`, run as `forge-march deps-clashes`). It reads forge.lock and the
installed manifests and asks no registry. The install still succeeds with status 0.

**Why a warning and not an error.** Solving with all requirements would refuse projects that
build today: the released `bastion` and `conduit` pin `depot` exactly.

**Limits.** Quiet without the `forge-march` program (`opam` installs lack it). A package under
`[patch]` is left out, since there the project overrides it on purpose. A git branch, a commit or a
path has no version in forge.lock, so nothing is said about those.

**Tests.** `forge/test/test_outdated.ml`: over its 40 generated registries, every `forge deps`
must warn of exactly the clashes the reference finds; plus the text, offline, `[patch]`, a run
without `forge-march`, and a project where everyone agrees. `forge add` has its own case: quiet when
the addition fits everyone, one warning when it moves a package past what another asks for.
