# The capability audit reads the version forge.lock names

2026-12-30.

`~/.march/cas/deps/<name>/` holds every version of a package that any project
on the machine uses. `forge audit`, the gate in `forge add` and `forge deps`,
`forge tree`, `forge why` and `forge licenses` looked a dependency up by name
only. With two versions in the cache that lookup is ambiguous, and they then
read the directory that holds both as if it were the package.

That directory has no `forge.toml`, so the walk stopped there. What the package
depends on was never looked at:

1. `web` 1.0 is locked and recorded in `forge.caps.lock`.
2. `web` 2.0 adds a dependency, `evil`, which declares `needs IO.Network`.
3. The project moves to 2.0 and runs `forge deps`. Version 1.0 is still in the
   cache, as it is after every upgrade.
4. The gate said `no new authority requested (evil, web)` and kept the change.
   `forge audit` then said `capabilities unchanged`.

## The fix

`Project.dep_root_dir` and `ForgeProject.dep_dir_locked` take the coordinates
from `forge.lock`, and every walk passes them:

- a version the lockfile names is that one, or not installed. It is never
  another version, as for a build;
- with no lockfile and several versions, the package is not installed. `forge
  audit --record` refuses, and says to run `forge deps`.

`forge deps` had the same lookup and was fixed in September
(`test_git_dep_children_with_two_versions_cached`).

## Tests

`forge/test/test_audit_march.ml`, "the version forge.lock names is the one read":
`audit`, `tree`, `why` and `licenses` from both the OCaml code and the March
program. Two more projects in `test_forge_march.ml`.
