# forge in March: `forge clean`

The fourth command to move, after `forge licenses`
(`2026-12-24-forge-march-licenses.md`). It was picked in place of
`forge audit`, which cannot move yet
(`specs/todos/2026-12-24-forge-audit-needs-march-parser.md`): it needs only
the project's root from the loader, and it is the first moved command that
changes the disk.

## What changed

- `forge/march/cmd_clean.march` (`ForgeCmdClean`): a port of
  `forge/lib/cmd_clean.ml`. It removes the dependency-grants files under
  `.forge` (`dep-grants-*`, `dep-grants.*.tmp`), then `.march/build`, with
  `--cas` also `.march/cas`, with `--all` the whole `.march`.
- It removes a tree by running `rm -rf`, as the OCaml code does, not with
  `Dir.rm_rf`. When something cannot be removed, OCaml forge shows rm's own
  message and goes on; so does this.
- `forge/march/forge.march`: `forge-march clean [--cas] [--all]`. The program
  now needs `IO.FileWrite`.
- `forge/bin/main.ml`: `clean` calls `March_program.run_or`. The OCaml code
  stays as the fallback.

## Checks (`forge/test/test_forge_march.ml`)

A new case, "forge clean leaves the same on disk from both". A tree is built
afresh for every run, at the same path for both forges. 12 trees, 4 forms of
the command each, plus the first tree from a subdirectory and 5 command lines
only forge reads: 57 comparisons. Each runs the OCaml code
(`FORGE_MARCH_BIN=off`), the March program alone, and forge handing over to
it, and compares what is printed, the exit status, stderr and the list of
every directory, file and link left.

The trees: one with every kind of name under `.forge` (the two forms that are
removed, eight near misses, a directory and two links with such a name) and
build output with a read-only file and a link out of the project; no `.march`
at all; `.march` as a file, a link and a dangling link; `build` and `cas` as
files, links and dangling links; `.forge` as a file; a directory that cannot
be written; a rejected manifest; no manifest.

The case also requires that at least 30 runs removed something, 8 failed, and
20 different results were left on disk, and a stand-in script checks the
arguments forge passes.

Twelve deliberate breaks of the March code each fail it: `dep-grants-` not
matched, the `.tmp` ending not required, the dot not required, no sweep,
`--all` removing only `build`, `--cas` leaving `cas`, only directories
removed, removing without the check that the path exists, another message,
warnings not printed, the sweep done for a rejected manifest, `--cas` and
`--all` swapped. The third one passed at first: no tree had a
`dep-grantsX.tmp`. The tree gained one and the break now fails.

## Not covered

- The test as root: nothing is unremovable for root, so rm's message is
  compared only when the test runs as another user. Checked once by hand as
  user 65534: both forges print
  `rm: cannot remove '<path>': Permission denied`, then `cleaned build/`, and
  exit 0.
- A machine with no `rm` on `PATH`. The OCaml code runs it through `sh`,
  which prints "not found"; the March program prints nothing. Both go on.

## Filed

`specs/todos/2026-12-24-io-no-stderr-write-without-newline.md`: `IO` has no
way to write to stderr without a line break. The port drops the last line
break of rm's message and uses `IO.warn`.
