# forge in March: `forge version`, `forge init`, and versions

The fifth and sixth commands to move (`forge/march/README.md`), after
`licenses` and `clean`. `forge version` brought the semver module with it,
which the resolver commands will need next.

## What changed

- `forge/march/text.march` (`ForgeText`): the four pieces of OCaml's standard
  library that forge's output and input depend on. `quoted` is `%S`
  (it was in `cmd_licenses.march`). `int_of_string` is `int_of_string_opt`:
  signs, the prefixes `0x 0o 0b 0u`, `_`, a plain decimal held to OCaml's
  63-bit int, and a prefixed value below 2^63 that wraps at 2^62. A March Int
  is 63 bits too, so the value is carried as two 31-bit parts. `order` is
  `String.compare`, `split_on` is `String.split_on_char`.
- `forge/march/semver.march` (`ForgeVersion`): a port of
  `resolver_version.ml` (`parse`, `to_string`, `compare` as `order`) and of
  `kind_of_string` and `bump` in `versioning.ml`.
- `forge/march/run.march` (`ForgeRun`): run a child, print what it wrote,
  give its status. `forge clean` uses it for `rm -rf` now.
- `forge/march/cmd_version.march` (`ForgeCmdVersion`): `rewrite_version_line`
  (from `versioning.ml`), `resolve_new` and the command. The OCaml code prints
  `OLD -> NEW` into a buffer and runs git before the buffer is written out, so
  what git prints on stdout comes first; the port prints in that order.
- `forge/march/cmd_init.march` (`ForgeCmdInit`), and `ForgeProject.basename`
  (OCaml's `Filename.basename`).
- `forge/march/forge.march`: `version [--tag] [--] [SPEC]` and `init`.
  `forge/bin/main.ml` hands both over with `March_program.run_or`. The OCaml
  code stays as the fallback.

## Checks (`forge/test/test_forge_march.ml`)

In the transcript:

- 86 texts through `int_of_string_opt`;
- 65 texts as versions: the error, or the version, its three bumps, and its
  order against every other text that is a version;
- 70 pairs of current version and bump through `resolve_new`;
- `rewrite_version_line` on 71 manifests with 3 new versions each;
- `basename` on the 15 paths.

Two new cases on disk, each run three ways (the OCaml code, the March program
alone, forge handing over to it) on a tree built afresh:

- `forge version`: 12 trees, 10 forms each, 8 more command lines. Compared:
  stdout, status, stderr, the manifest, and the repository's commits, tags and
  `git status`. The case requires at least 15 runs that made a tag, 30 that
  failed and 30 that rewrote the manifest.
- `forge init`: 7 directories.

31 deliberate breaks of the March code. 29 failed the test at once. Two did
not, and each found something:

- **`ForgeText.compare` with its sign swapped passed.** The function was never
  called: a compiled `M.compare(a, b)` on two strings runs the builtin
  `compare`. That is a compiler bug, filed as
  `specs/progress/2026-12-25-qualified-compare-calls-the-builtin-when-compiled.md`.
  The functions are named `order` now, and the break fails.
- **A negative version component accepted passed.** No text had one: a minus
  sign ends the core of a version, so a component is negative only when a
  prefixed number wraps. Four such texts were added, and the break fails.

## A fixture that wrote outside its directory

The first `forge init` fixture had `forge.toml` as a link to `/nowhere`. OCaml
forge writes through a dangling link, so as root the test created the file
`/nowhere`. Every fixture's dangling link now points to a name inside the
test's own directory.

## Not covered

- A version number at OCaml's largest int, where a bump overflows.
- A machine with no `git` on `PATH`.
- A forge.toml that cannot be written (`forge init` in a read-only
  directory, `forge version` on a read-only manifest). Here the two differ on
  purpose: OCaml forge stops with an uncaught exception ("internal error",
  status 125), the March program reports `<path>: cannot be written` and
  exits 1. The test runs as root in some places, where nothing is read-only,
  so this is not in it. Checked by hand as user 65534.
