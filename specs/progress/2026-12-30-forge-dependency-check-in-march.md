# The dependency check of `forge check` runs in March

2026-12-30. Round 2a of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge/march/deps_check.march` (`ForgeDepsCheck`) ports `deps_preflight` and
what it stands on: the package hash, the cache of registry archives, the
offline rules, and fetching a tree that does not match again. `forge check`
hands over to `forge-march` at once, and no longer loads the project or hashes
the packages in OCaml first.

Two cases still start in OCaml: a registry package that has to be downloaded
(exit 3, see `forge/march/README.md`), and a project with a `rules.dl`.

## A bug found in the OCaml hash

`Resolver_cas_package.collect_files` asked `Sys.is_directory` about each
entry. That raises on a symbolic link that leads nowhere, and the handler was
around the whole directory: the entries not yet seen were left out of the
hash. With such a link in a package, most of its files could change and the
check against forge.lock still passed. Which files counted depended on the
order the file system lists a directory in, so two machines could disagree.
Such a link now counts as an empty file. The hash of a package that holds one
changes, so its forge.lock needs a new `forge deps`.

## Tests

- `forge/test/test_forge_march.ml`, two cases: the hash of 200 generated trees
  and 15 checksum texts; and 48 project setups, each online and offline, run
  by OCaml forge, by forge with the program, and by the program alone,
  comparing stdout, stderr, status, the compiler calls and the whole cache.
- `forge/test/test_cas_package.ml`: a dangling link hides no file.

## Differences left

When renaming a tree into place fails, the two give a different reason: March
file errors do not carry the system's text in the same form.
