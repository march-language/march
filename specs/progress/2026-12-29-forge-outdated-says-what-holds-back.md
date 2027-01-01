# `forge outdated` says what holds a dependency back

Logged 2026-12-29.

`forge outdated` said that a newer release exists and to change `forge.toml`. Often that is not
what stands in the way: another package pins the dependency.

**What landed**

- `forge/march/outdated.march` (`ForgeOutdated`): the report under the table, as Datalog rules
  over the locked versions, the releases, and what every installed package asks for. For each
  requirement that does not allow the newest release: what the asker's own newest release asks
  for. Also the newest release every requirement allows, what `forge deps` would change, and
  what is installed against a requirement.
- `forge/lib/cmd_outdated.ml` finds the releases, prints the table, writes the facts, and unpacks
  the newest release of an outdated package that asks for an outdated one. Without `forge-march`
  it prints the table and its old last line.
- `pick_latest` leaves pre-releases out unless the installed version is one: no ordinary
  requirement selects them. `forge impact` uses it too.

**Why `forge deps` shows up in the report.** It does not combine requirements; the one nearest to
the project decides and the others are dropped without a word
(`2026-12-30-forge-deps-warns-about-unmet-requirements.md`; it warns since). "Held back" alone would say
an upgrade cannot happen that the next `forge deps` makes.

**Tests.** `forge/test/test_outdated.ml`: 40 generated registries, installed with the real
`forge deps`, compared with a plain reference; then `forge deps` runs again and must change what
the report said. The run fails if a kind of answer never came up. Fixed cases: the text, a run
without `forge-march`, a path dependency, a pre-release, a registry that does not answer, a
package that is not installed. The registry client is a shell script, so there is no network.

**Limits.** Only the newest release of a blocking package is looked at. For a dependency that only
other packages name, the report does not say what `forge deps` would install.
