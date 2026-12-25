# forge in March: constraints, the lockfile, and four `toolchain` commands

The round after `version` and `init`
(`2026-12-25-forge-march-version-init.md`). Two library modules the resolver
commands need, and the first commands that use one of them.

## What changed

- `forge/march/constraint.march` (`ForgeConstraint`): a port of
  `resolver_constraint.ml`: `parse`, `to_string`, `satisfies`, with `~>`
  written out as its two bounds and the pre-release rule.
- `forge/march/lockfile.march` (`ForgeLockfile`): a port of
  `resolver_lockfile.ml`, pure (the file's text is an argument): `of_text`
  (`read`), `section_key`, `format_version`, `toolchain`,
  `compute_manifest_hash` (`Crypto.sha256`), `has_drifted`, and `to_text`
  (`write`). One thing the OCaml reader does that is easy to miss: a
  `[[package]]` with no name is dropped, but its other fields stay for the
  next package. The port keeps that.
- `forge/march/toolchain.march` (`ForgeToolchain`): the local part of
  `toolchain.ml`: `valid_tag`, the `.march-version` pin and the walk up to
  find it, the active toolchain (the target of `~/.march/current`),
  `march_command`, `check_constraint`, `toolchain_drift`, and the commands
  `list`, `which`, `pin`, `uninstall`.
- `ForgeText.shell_quoted` (OCaml's `Filename.quote`).
- `forge/march/forge.march` and `forge/bin/main.ml`: the four commands are
  handed over. `toolchain install`, `use` and `list --remote` stay in OCaml
  (the network, tar, making a link).

## A bug this found in OCaml forge

`forge toolchain list` ended with an internal error when
`~/.march/versions` held a dangling link: `Sys.is_directory` raises there, and
the `exception` case of the `match` around `Sys.readdir` does not cover the
filter. The March port listed the toolchains; the comparison showed the
difference. `Toolchain.installed_tags` skips such an entry now.

## Checks (`forge/test/test_forge_march.ml`)

In the transcript: 57 constraint texts (the error, or the constraint printed
and tested against every version text); 196 lockfile texts (19 by hand, 27
from the OCaml writer on generated entries, 150 damaged copies); the writer's
text for those 27 sets; the hash of 64 manifests and that a lockfile holding
it has not drifted; 21 tags (with their shell quoting), 14 pin files, 56
`march` requirements, 7 drift pairs.

A new case on disk, "forge toolchain list, which, pin and uninstall do the
same from both": 13 trees, 11 forms each, 7 more command lines, each from the
OCaml code, the March program alone and forge handing over. Compared: stdout,
status, stderr (the warning for a bad pin, printed twice by `which`), every
file left, the pin file and the active link.

38 deliberate breaks. 35 failed the test at once. Of the other three:

- two change nothing that can be seen, so no test can fail on them: not
  dropping a leading `v` before counting a version's parts (the count is the
  same), and reading comment lines of a lockfile as keys (`# name` is never
  a key the reader knows);
- one was a gap: no lockfile text had a lone `[` inside a package. One was
  added and the break fails.

## On purpose not the same

Writing a pin where `.march-version` cannot be written (it is a directory):
OCaml forge stops with an uncaught exception, status 125; the March program
reports `<path>: cannot be written`, status 1. Those two runs are left out of
the comparison and named in the test.

## Filed

`specs/todos/2026-12-25-no-readlink-in-stdlib.md`: the stdlib cannot read or
make a symbolic link. The port runs the `readlink` program.

## Not covered

- A machine with no `readlink` or `rm` on `PATH`.
- `uninstall` when `rm -rf` fails (nothing fails for root; the message is
  `command failed: rm -rf '<dir>'`, with the directory quoted as
  `Filename.quote` does, which the transcript does compare).
