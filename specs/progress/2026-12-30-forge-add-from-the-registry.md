# `forge add NAME` chooses a release

2026-12-30. `forge/march/cmd_add.march` and `forge/lib/cmd_add.ml`.

`forge add a` wrote `version = "*"`, which `Resolver_constraint.parse` refuses, left the line
in forge.toml and ended with status 0.

- **Which release:** the newest stable one that is not retired and that every requirement on the
  package allows which is there already: in the other sections of forge.toml, and in the
  manifests of the installed packages. `forge deps` goes by the project's own requirement and
  drops the others, so a release they do not allow would have been installed without a word.
- **What is written:** `~> MAJOR.MINOR`; `~> MAJOR.MINOR.PATCH` or the exact version when
  `forge deps` would take another release for the shorter one.
- **`NAME@REQUIREMENT`** takes a release of the user's choice. An option `--version` is not
  possible: cmdliner has one for every command.
- **When nothing fits**, or the registry does not know the package, forge.toml is not touched and
  the status is 1. An add that fails later is undone too:
  `2026-12-30-forge-add-undoes-a-failure.md`.

Not looked at: which toolchain a release asks for. The registry's answer does not say, and
`forge deps` does not check it for a dependency either.

`--force` added a second line for the package, and the first one counted. It replaces the
line now and keeps its `grant`: without one the package would have been free to use
anything the project may. An entry on several lines, or with a section of its own, is
left to the author.

Test: `forge/test/test_resolver.ml` (`forge-add`), `forge/test/test_forge_march.ml` ("forge add
chooses a release, and replaces an entry, the same from both").
