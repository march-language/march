# `forge add NAME` never works for a registry package

`forge add a`, where the registry has `a` 1.0.0:

```
added a to [deps]: { registry = "forge", version = "*" }
resolving dependencies...
warning: dep resolution failed: a: invalid version constraint "*": invalid version '*': ...
the entry was added to forge.toml — run `forge deps` to retry.
```

It exits with 0 and leaves the line in forge.toml, so every later `forge deps`
fails too. `*` is not a constraint (`Resolver_constraint.parse`), and there is no
option to give another. Both the OCaml code (`Cmd_add.run`) and the March program
(`ForgeCmdAdd.source`) do this.

What to decide:

- which requirement to write: the newest release that is not a pre-release, as
  `~> 1.2` or as an exact version, which is what the packages in the registry
  use for each other;
- an option for another one, such as `forge add a --version "~> 1.0"`;
- whether a failed install should take the line out again and exit with 1.
