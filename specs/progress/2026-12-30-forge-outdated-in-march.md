# `forge outdated` runs in March, and so do registry downloads

2026-12-30. Round 3a of `specs/plans/2026-12-30-forge-in-march-plan.md`.

- `forge/march/registry.march` (`ForgeRegistry`) runs the registry client and
  reads its answers: a package's versions, and an archive checked against its
  checksum.
- `forge/march/archives.march` (`ForgeArchives`) is the archive cache.
- `forge/march/cmd_outdated.march` (`ForgeCmdOutdated`) is `forge outdated`,
  with the preview of what an upgrade would newly be allowed to do. The report
  under the table (`forge/march/outdated.march`, from the day before) gets what
  the registry said directly, not through a file.
- The dependency check in front of `check`, `run`, `build`, `test`,
  `interactive`, `bench` and `query` now downloads a package itself. Before,
  it handed that case back to OCaml.

The registry client stays a separate program: it needs OpenSSL, and
`forge-march` is a static binary. forge compiles it, and only when the March
program asks for it (`forge/march/README.md`, "The dependency check, and
the registry client").

A project can pin a `march` that has no `march caps --declared`. The program
then exits with status 3 before it prints anything, and forge runs the OCaml
code.

## Tests

`forge/test/test_forge_march.ml`, "forge outdated asks the registry and reports
the same from both". The client is a shell script that logs its arguments and
environment, so the test also compares how many times it runs and checks that it never sees
`FORGE_TOKEN`.
