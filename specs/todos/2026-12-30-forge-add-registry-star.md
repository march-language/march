# `forge add NAME` cannot add a registry package

Logged 2026-12-30 (found while testing the `forge add` warning).

`forge add conduit` writes `conduit = { registry = "forge", version = "*" }`
(`forge/lib/cmd_add.ml`), and the resolver does not know `"*"`
(`forge/lib/resolver_constraint.ml`):

```
warning: dep resolution failed: conduit: invalid version constraint "*": invalid version '*': ...
the entry was added to forge.toml -- run `forge deps` to retry.
```

The command exits 0, installs nothing and leaves a `forge.toml` that `forge deps` refuses. Running
`forge deps` again gives the same error. Adding from git or from a path works.

A dependency written without a `version` key gets the same default `"*"` (`forge/lib/project.ml`,
`forge/march/project.march`), so it should fail the same way; not run.

**Two ways to fix it.**

- Ask the registry for the newest release that is not retired and write `version = "~> X.Y"`. The
  project then has a real bound, and an unknown package name can be refused before `forge.toml` is
  touched.
- Make `"*"` mean any release, in the OCaml and the March constraint reader (they are held equal by
  `forge/test/test_forge_march.ml`, which lists `"*"` among the texts both reject). Smaller, but a
  later `forge deps` can then move the project across a breaking release.

The first is the better default; the second is also needed if a missing `version` key should work.
Either way a failed add should restore `forge.toml` and exit non-zero, as a refused capability
change already does. Then give the `forge add` case in `forge/test/test_outdated.ml` a registry
package too.
