---
name: forge-add
description: Add or upgrade a dependency in a March project's forge.toml (registry, git, or local path), including dev- and test-only dependencies, what an upgrade would break, and the capability-baseline check. Use when a project needs a new library or a newer version of one.
---

# forge add

`forge add NAME` writes a new dependency line into `forge.toml`. There are four sources: registry (default), git, git at a ref, and local path.

## Forms

### Registry (default)

```bash
forge add conduit
forge add bastion
```

Takes the newest stable release that fits what the project and its packages already ask for, and
writes a requirement such as `~> X.Y`. `forge add conduit@1.4.2` takes a release of your choice.
If the add fails, it exits 1 and `forge.toml` and `forge.lock` stay as they were. Choose the table with a flag:

```bash
forge add --dev some_helper        # [dev-deps]: dev and test
forge add --test some_test_helper  # [test-deps]: tests only
forge add --dev-only some_tool     # [dev-only-deps]: dev only, not tests
```

### Capability baseline

If the project has a capability baseline (`forge.caps.lock`, written by `forge audit --record`),
every dependency the add brings in or changes is compared against it. One that asks for a
capability the baseline does not grant is refused: the delta is printed, `forge.toml` and
`forge.lock` are restored, and the command exits non-zero. Read the delta, then re-run with
`--accept-caps` only if the new capabilities are intended (it records them in the baseline).

### Git

```bash
forge add my_lib --git=https://github.com/user/my_lib.git
forge add my_lib --git=https://github.com/user/my_lib.git --branch=develop
forge add my_lib --git=https://github.com/user/my_lib.git --tag=v1.2.0
forge add my_lib --git=https://github.com/user/my_lib.git --rev=abc123
```

`--rev` pins an exact commit; `--tag` pins a named tag; `--branch` tracks a branch (default `main`).

### Local path

```bash
forge add my_lib --path=/Users/me/code/my_lib
```

Use for local development when iterating on a library and its consumer together.

## Upgrading

Ask what the new version would do before you install it:

```bash
forge outdated                       # which have a newer release, and whose requirement holds each one back
forge impact my_lib                  # the newest release, or the head of the branch it follows
forge impact my_lib --to v2.0.0      # a release, or a git tag, branch or commit
forge impact my_lib --path ../my_lib # a copy on disk
```

It lists what would stop compiling with the change behind each error, new warnings, and code that
still compiles but runs changed code. It changes nothing on disk; status 1 means something breaks.
Fix or plan for that list, then upgrade: for a registry or tag dependency change its version in
`forge.toml` and run `forge deps`; for a branch dependency run `forge deps update my_lib`.
`forge deps` goes by the requirement nearest to the project. When another package asks for
something else it installs anyway and prints `warning: ... is installed, but ... asks for ...`:
don't ignore that line, pick versions that agree, or tell the user. If the project has a
capability baseline, `forge audit --paths` then shows which calls reach something new.

### Overwrite existing

```bash
forge add my_lib --force
```

Required if `my_lib` is already in `forge.toml`. It changes the entry in
place and keeps its `grant`. An entry on several lines, or with a table of its
own, you edit by hand.

## After adding

1. `forge add` resolves the dependency itself. `forge deps` installs everything `forge.lock`
   names (after a manual `forge.toml` edit); `forge deps update [NAME]` updates.
2. Run `forge search --rebuild` so subsequent searches include the new module.
3. Import it in a `.march` file: `use MyLib` (or whatever the module name is).
4. Run `forge check` to confirm the types line up.
5. Give it only the authority it needs: `forge audit --narrow` proposes a `grant`, `--apply` writes it.

## Verifying what was added

Check `forge.toml`: the new entry appears under `[deps]` (or `[dev-deps]`, `[test-deps]`,
`[dev-only-deps]`), and `forge.lock` records the resolved version.

If you're unsure of the correct module name for a registry dep, `forge archives` lists the
installed archives, and `forge search` after install surfaces its public modules.
