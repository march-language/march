# forge's check cache now caches passing checks with warnings

**Filed:** 2026-12-02 (measured on forgepm in `specs/plans/incremental-codegen-cas-baseline-4.md`
§12). **Done:** 2026-12-02.

## The problem

`Cmd_build.check_all` (`forge/lib/cmd_build.ml`) skipped `march check` on a repeat build only
through a `.clean` marker, and wrote it only when the check reported zero errors **and zero
warnings**. A project with any warning (forgepm has 14) re-ran the full check on every
`forge build`, even with nothing changed: ~18 s on forgepm after March #1390, 120 s before it.

A second gap made caching warnings risky: `check_all_cache_key` hashed the checked files, the
compiler identity, the `MARCH_LIB_PATH` *string* and the grants file, but not the files on that
path. Editing a `path = "../dep"` dependency in place left a stale marker.

## The fix

- A passing check (exit 0, no errors) is cached whatever it printed. The entry is
  `.forge/check-cache/<key>.pass`, holding the diagnostics with ANSI colour removed (empty when
  the check printed nothing), plus `<key>.pass.color` with the coloured text when the run that
  wrote it coloured its output (stderr was a terminal). A hit replays the text to stderr
  (the coloured copy only when stderr is a terminal and the copy exists) and returns the counts
  `count_diagnostics` reads from it, so `print_build_summary` and the exit status are what the
  live run produced. Same shape as the compiler's own replay (`Cas.store_diagnostics`,
  observability plan B7.1). Hints are replayed too; the old zero-warning marker dropped them.
- A check with errors is never cached.
- The key (now tagged `forge-check-cache v2`, so old `.clean` markers simply miss) adds, for
  each `MARCH_LIB_PATH` directory (`lib_dirs_of_env`, the inverse of `lib_path_env`'s quoting),
  the path and `Digest.file` of every `.march` file and `.march.spans` sidecar under it
  (`lib_dir_sources`, walked like the resolver's `collect_lib_files`).
- `forge new`'s `.gitignore` now ignores `/.forge/check-cache/`: entries hold this machine's
  absolute paths.

Cost of the key on forgepm (610 library files, four dependencies), load average ~90:
39–54 ms per build with `Digest.file` per file (63–133 ms with an earlier version that copied
every file into one buffer), against ~60 ms for the existing compiler-identity hash. No
`(size, mtime)` pre-check: it would save tens of milliseconds and add a staleness hazard.

## Measured (forgepm `a7f7895`, scratch copy, deps at the locked tags by path)

Compiler `69902fb8` + `ac317d9a` (the §14 configuration; current `main` rejects forgepm under
ocap phase 8c, and so does `3bd5c27a`'s first parent `c222033c`, whose 8c phase already errors
on forgepm's own `Repo.transaction` callers). Same session, interleaved:

| `forge build`, nothing changed | before | after |
|---|---|---|
| run 1 | 52.96 s (check 51.5 s, compile 0.84 s) | 0.69 s (compile 0.22 s) |
| run 2 | 22.13 s (check 21.3 s, compile 0.26 s) | 0.51 s (compile 0.19 s) |

The replayed stderr is byte-identical to the live run's (14 diagnostics), and so is stdout apart
from the elapsed time.

## Tests

`forge/test/test_build_check.ml`, with a logging `march` first on `PATH` counting `march check`
invocations: a warning-only check is not re-run and replays the same text and counts (also via
`forge build`); a `lib/` edit re-runs; a path dependency's edit re-runs (red before the key fix:
expected 2 invocations, got 1); a failing check runs every time; `lib_dirs_of_env` round-trips
the quoting.
