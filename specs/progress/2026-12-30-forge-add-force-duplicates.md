# `forge add --force` changes the entry that is there

Logged and done 2026-12-30.

`--force` appended a second line to `forge.toml`. The first entry for a name decides, so the old
one stayed in use while the command printed `done.`.

**What landed.** `replace_dep` in `forge/lib/cmd_add.ml` rewrites the entry in place, whether it is
inline, the short form (`depot = "0.9.1"`) or a `[deps.NAME]` table.

- The entry's `grant` is kept. Losing it would lift the limit on the dependency without a word.
- Comments, order and other sections stay as they were.
- A second entry for the same name in that section, such as one an older `--force` left, is removed.
- With no entry to change, it adds one as before. A failed `--force` restores the file.

**Not covered.** forge still reads a `forge.toml` with the same key twice without complaint.

**Tests.** `forge/test/test_outdated.ml`, "forge add --force": exact file text for each form.
