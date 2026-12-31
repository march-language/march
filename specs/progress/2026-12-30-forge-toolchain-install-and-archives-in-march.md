# Installing toolchains and tools runs in March

2026-12-30. Rounds 3d (second half) and 3e of
`specs/plans/2026-12-30-forge-in-march-plan.md`.

- `forge/march/toolchain_install.march` (`ForgeToolchainInstall`): `forge toolchain
  install`, `use`, `list --remote`, and `forge upgrade`.
- `forge/march/cmd_archive.march` (`ForgeCmdArchive`): `forge install NAME@SOURCE`,
  `uninstall`, `archives`, `update` and `verify`.

Offline, what needs the network is refused by OCaml, before the program starts.

## Bugs found in the OCaml code, fixed in both

- **`forge update` left the old code in place.** The new version was copied over the
  old with `cp -r forge`, which puts a directory inside one that is there: the
  new code ended up in `forge/forge` and the old one ran. `forge update` said
  `updated to 8bdccc00` and `forge verify` said `ok`. The same for `forge install
  --force`. A new version now takes the place of the old one.
- **The clone went to a path in /tmp that anyone could guess.** Its number came from
  `Random.int` with no seed, so it was the same in every run. Another user of
  the machine could make that directory first and change the code before it was
  installed. It is a new directory only this user can write now.
- **`forge update NAME` and `forge verify NAME` ended with 0** for a name that is not
  installed, after printing an error. They end with 1.

After updating forge, run `forge install NAME@SOURCE --force` for a tool that
`forge update` updated before.

`GITHUB_TOKEN`: see `specs/progress/2026-12-30-github-token-not-on-the-command-line.md`.

## Tests

`forge/test/test_forge_march.ml`, "installing, choosing and upgrading a toolchain is
the same from both" and "installing, updating and checking tools is the same from
both".
