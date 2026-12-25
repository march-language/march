# forge in March: `forge licenses`

The next command after `tree` and `why` (see
`2026-12-24-forge-march-handover.md`). It moved by the steps in
`forge/march/README.md`.

## What changed

- `forge/march/project.march`: `FpProject` gained `version` (default
  `"0.1.0"`) and `license` (the text as written, or none), the two fields of
  `Project.project` that `forge licenses` reads.
- `forge/march/warn.march` (`ForgeWarn`): printing a manifest's unknown-key
  warnings once each. It was private to `cmd_tree.march`; two commands need
  it now.
- `forge/march/cmd_licenses.march` (`ForgeCmdLicenses`): a port of
  `forge/lib/cmd_licenses.ml`. The pure part (`license_str`, `any_missing`,
  `format`) and the walk over the installed dependencies. `--json` writes
  strings the way OCaml's `%S` does (`String.escaped`: `\ddd` in decimal for
  every byte outside printable ASCII), the table pads by bytes, and the rows
  are sorted by the bytes of their names, as OCaml's `compare` sorts them.
- `forge/march/forge.march`: `forge-march licenses [--json] [--strict]`.
- `forge/bin/main.ml`: `licenses` calls `March_program.run_or`. The OCaml
  code stays as the fallback.

## Checks (`forge/test/test_forge_march.ml`)

- The transcript's project line now has the version and the license, and 7
  manifests were added for them (a bare version, a blank license, a license
  that is not a string, `[project]` in place of `[package]`).
- 44 sets of rows (4 by hand, 40 generated from names, versions and licenses
  that hold quotes, backslashes, tabs, line breaks, a form feed, `\b`, DEL,
  bytes above 127, and names shorter and longer than the column): the order,
  the table, the JSON and `any_missing` must be the same from both.
- The projects on disk gained versions and licenses (one blank, one with
  blanks around it, one with characters JSON must escape, one version longer
  than its column, one name longer than its column). 19 runs of `licenses`
  were added to the program comparison: plain, `--json`, `--strict`, both,
  offline, from a subdirectory, a project whose dependencies all have a
  license, one with no dependencies, no `forge.toml`, and three rejected
  manifests.
- The handover case gained those 19 and six more command lines (options in
  both orders, `--offline` in two positions, a stray argument, a repeated
  option), and three checks of what forge passes to the program.
- Thirteen deliberate breaks of the March code each fail the test: column 23
  wide, byte 127 not escaped, the order reversed, the license not trimmed,
  another default version, the `license` key misspelt, a rejected manifest
  dropped from the list, dependencies of dependencies not visited, another
  `--strict` message, `--strict` ignored, warnings not printed, `--json` and
  `--strict` swapped, another "no dependencies" text.

## Not covered

A name or a license with a NUL byte: the test writes its rows as March string
literals, which cannot hold one.

## Not done

`forge audit` was the other suggested command. It reads every `.march` file
of every dependency with the compiler's parser to find the `needs`
declarations, so it cannot move before there is a way to do that from March.
See `specs/todos/2026-12-24-forge-audit-needs-march-parser.md`.
