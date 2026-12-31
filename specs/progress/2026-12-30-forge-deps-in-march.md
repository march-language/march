# `forge deps` runs in March

2026-12-30. Round 3c of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge/march/cmd_deps.march` (`ForgeCmdDeps`) ports `Cmd_deps`: `forge deps`,
`forge deps --offline`, `forge deps update`, and the install half of
`forge add`. The capability gate around it is still OCaml (round 3d).

## How the program gets the registry client

It finds out that it needs the client in the middle of a run, after cloning.
So it runs the forge that started it, with a hidden command:
`forge --registry-client FILE`. That replaced the first design of the
dependency check, where the program stopped with status 3 and forge ran it
again from the start.

## Bugs found in the OCaml code, fixed in both

- **A relative path dependency was looked up from the directory forge ran in.**
  It has to be looked up from the project that declares it. `forge deps` in a
  subdirectory said `path dep 'a' not found`, and so did a path dependency of a
  dependency anywhere but beside the project.
- **The order of `forge.lock` followed two hash tables**: the solver's answer and
  the grouping of the next level by project. It is now the order in which the
  packages are found, and registry packages by name.

## Known differences

- When a rename fails, the reason is the program's own text, not the
  system's.
- When forge.lock cannot be written, the program reports an error (status 1);
  the OCaml code ends with an uncaught exception.

## Tests

`forge/test/test_forge_march.ml`, "forge deps installs, locks and reports the
same from both".
