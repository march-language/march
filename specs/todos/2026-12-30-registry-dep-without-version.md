# A registry dependency without a `version` cannot be installed

Logged 2026-12-30.

`depot = { registry = "forge" }` is read as version `"*"` (`forge/lib/project.ml`,
`forge/march/project.march`), which the constraint reader rejects:

```
error: depot: invalid version constraint "*": invalid version '*': invalid version component in '*'
```

The message names a `"*"` that the user never wrote. Either say that `depot` needs a `version` (and
suggest `forge add depot`), or let `"*"` mean any release in both constraint readers.
