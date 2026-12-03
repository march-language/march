# forge fix: one compiler run per project (2026-12-03)

## Symptom

`forge fix` took about 10 minutes on bastion (76 files) and about 4 on conduit (45 files).
`ps` showed it running `MARCH_LIB_PATH=... march --check-json <file>` once per file, one after
another. Each of those runs typechecks the whole program the file loads (the project's lib
directories and every dependency), and its fix verification
(`bin/fix_verify.ml`, specs/progress/2026-11-06-fix-applicability-tiers.md) re-checks the
program again in a child for each batch of fixes. `forge check` and `forge build` don't do this:
`Cmd_build.check_all` checks the whole project in one `march check`.

## Change

**Compiler (`bin/`).** `march --check-json F1 F2 ...` now takes several files. The first is the
entry; one run checks the program it loads and prints the NDJSON diagnostics of every user file,
in the same format as single-file `--check-json`. A single-file run is unchanged.

- **Fix verification** (`Fix_verify.verify_files`) tries each listed file's machine-applicable
  fixes the way `march --check-json FILE` would: in the program with FILE as the entry, its text
  patched through `--fix-verify-source`, compared against that program's unpatched codes. It
  does not use the multi-file run's own program. Which modules a run loads, and so which
  diagnostics it reports, depends on its entry. On conduit, `Conduit.API`'s
  `capture_exceeds_signature` showed up under 2 of 45 entries, and a fix in `cron_scheduler`
  that surfaces it was downgraded when it was judged in the root module's program. A file with
  fixes costs one re-check for its baseline (none for the entry) plus one for its fixes
  together. The files' re-checks run side by side (`MARCH_FIX_VERIFY_JOBS`, default
  min(8, cores/2)). When a file's fixes aren't clean together, the first eight are tried one by
  one, as before. A machine-applicable fix in a user file that wasn't listed (a dependency on
  MARCH_LIB_PATH) is downgraded, because nothing tried it.
- **A listed file the entry did not load** (outside the entry's directory and MARCH_LIB_PATH)
  gets the single-file run it would have had on its own, and its lines are passed through.
- **An entry that does not parse** prints its parse diagnostics. The rest of the files then go
  to one more run.

This also fixes a bug in the per-file runs. Single-file verification applied every candidate
fix to the entry's text, including fixes in other files at their own line numbers. So a batch
with any foreign fix was never clean, and each file's own fixes depended on landing among the
first eight candidates program-wide. Now each file's fixes are applied to that file only.

**forge (`forge/lib/cmd_fix.ml`).** In a project, `forge fix` makes that one call
(`collect_project_fixes`). The entry goes first: an app's or tool's entry, otherwise a library's
`lib/<package>.march` when it exists. Fixes are grouped by file and applied as before, with the
same output and exit status. `forge fix PATH...` keeps one run per file, because its files are
separate programs. `forge fix --contracts` also keeps one run per file, because each run compiles
its file. The optional step of skipping the pass via `check_all`'s cache wasn't done: that cache
records `march check`'s text output, which isn't the `--check-json` diagnostic set (no hints, no
fixes), so an empty entry can't prove there's nothing to fix.

## Evidence

- `forge/test/test_build_check.ml`, "forge fix / one compiler run fixes every file of a
  project": a library with three files that each need a fix. It counts `--check-json`
  invocations through a logging `march` wrapper. Old code: 4 runs (red). New code: 1 run, all
  three files fixed, and a second `forge fix` finds nothing.
- Parity on conduit at the commit before its 0.9.0 capture-set migration (45 files, depot as a
  path dependency): old forge (built from main) against new forge, with the same compiler. The
  `diff -r` of the two `lib/` trees is empty. Both print the same seven `fixed` lines and the same
  summary (`7 files changed, 7 fixes applied`); only the order of the lines differed, because it
  was hash order. `apply_items` now prints them in path order. Wall time: old 547 s (machine
  shared with other sessions' compiles), new 16 s.
