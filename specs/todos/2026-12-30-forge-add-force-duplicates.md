# `forge add --force` adds a second entry and the old one wins

Logged 2026-12-30.

`forge add tool --path ../one`, then `forge add tool --path ../two --force`, prints `done.` and
leaves both lines in `forge.toml`:

```
tool = { path = "../one" }
tool = { path = "../two" }
```

`forge.lock` still says `source = "path:../one"`: the first entry decides, so `--force` changes
nothing. `insert_dep_line` in `forge/lib/cmd_add.ml` only ever inserts. It should replace the
existing entry in that section (which may span lines, or be a `[deps.tool]` table).

A `forge.toml` with the same key twice in one table is also not valid TOML; forge's reader could
report it.
