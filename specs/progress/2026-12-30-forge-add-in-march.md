# `forge add` and the capability gate run in March

2026-12-30. The first half of round 3d of
`specs/plans/2026-12-30-forge-in-march-plan.md`.

- `forge/march/cmd_add.march` (`ForgeCmdAdd`) ports `Cmd_add`.
- `forge/march/gate.march` (`ForgeGate`) ports `Cmd_audit.gate_dependency_change`,
  which `forge add` and `forge deps` ask before they keep a change.
- `forge/lib/dep_change.ml` runs the program and finishes: it shows the calls that
  reach a refused capability, records the calls of an accepted change, and puts
  the old files back. Those need `march facts`, which forge collects
  (`forge/march/README.md`, "who puts the files back").

Offline, `forge add` refuses everything but `--path` in OCaml, before the program
starts.

## Found on the way

- `forge audit` and the gate did not look at what an upgrade brings in: fixed,
  `specs/progress/2026-12-30-audit-reads-the-locked-version.md`.
- The gate does not look at development dependencies:
  `specs/todos/2026-12-30-capability-gate-skips-development-dependencies.md`.
- `forge add NAME` writes a requirement forge cannot read:
  `specs/todos/2026-12-30-forge-add-from-the-registry-never-resolves.md`.

## Tests

`forge/test/test_forge_march.ml`, "forge add, and what a change may bring in, is
the same from both". `test_audit_paths.ml` covers the calls that are shown and
recorded.
