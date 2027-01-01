# A `forge add` that fails changes nothing

Logged and done 2026-12-30.

When the install failed, `forge add` kept the entry in `forge.toml`, said "run `forge deps` to
retry" and exited 0. A script could not tell, and every later `forge deps` failed on that entry.

**What landed** (`forge/lib/cmd_add.ml`, `forge/march/cmd_add.march`, `forge/march/dep_change.march`).
For any kind of dependency, `forge.toml` and `forge.lock` are put back as they were, the error is
printed with "`NAME` was not added; forge.toml is as it was.", and the status is 1. An add that the
capability gate refuses was undone already.

**Tests.** `forge/test/test_outdated.ml`, "forge add from the registry" and "forge add --force";
`forge/test/test_forge_march.ml` ("undone") holds the two programs to the same files, output and
status.
