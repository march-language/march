# `forge deps` drops every requirement but the nearest

Logged 2026-12-29, found while building the `forge outdated` report.

When two packages ask for the same registry dependency, `forge deps` keeps the first requirement
it meets (`dedup` in `forge/lib/cmd_deps.ml`, "nearest-wins") and drops the others silently. With
`forge.toml` asking for `depot = "0.9.1"` and `bastion 0.9.0` for `depot = "0.4.1"`, it installs
depot 0.9.1 and says nothing. The solver (`resolver_pubgrub.ml`) could combine them, but it is
given one requirement per package and releases with no dependencies ("Register each version with
empty deps for now").

`forge outdated` now lists such a dependency under "Installed against a requirement". What is
left to decide is what `forge deps` should do:

- print the same lines as a warning after it installs (small; `outdated.march` has the rule), or
- solve with all requirements and fail on a conflict, with `[patch]` as the way out. The released
  `bastion` and `conduit` pin `depot` exactly, so this would refuse projects that build today.
