# `march check` no longer re-parses the library path once per file (2026-12-02)

Plan: `specs/plans/2026-12-02-march-check-resolver-cache-plan.md`.

## Problem

`run_check_cmd` (`bin/main.ml`) calls `Resolver.resolve_imports` once per listed file, and
`forge build` / `forge check` list every file in `lib/`. Each call read, parsed and desugared
every file on the library search path, built a reachability seed for each, and answered each
`find_file` miss by re-reading every library file looking for a `mod X` line. Almost all of
that is the same in every call of one run.

## What changed

`lib/resolver/resolver.ml` keeps a process-wide per-file cache (`file_cache`):

- **Entry**, keyed on the path string the file is opened under (that string is what the
  file's spans record, so a relative and an absolute spelling of one file do not share an
  AST): the source, its digest, the digest of its span-remap sidecar (`<file>.spans`), and
  lazily its reachability tokens (`referenced_name_tokens`), its `mod NAME` lines (exactly
  what the old `file_declares` scan matched), and its parse.
- **Parse**, stored as `P_error (msg, line, col)` or `P_ok` with the
  `desugar_module ~is_entry:false` result and its anchors, global-effect flag and seed. A
  desugared AST is also keyed on `desugar_env_key ()` plus the file's
  `Desugar_actor_names.is_stdlib_file` answer.
- An entry is used only while the content and sidecar digests match; a new version replaces
  it (one entry per path).

Per call, each file is read once (`read_memo`: the digest check needs the bytes anyway) and
each directory walked once (`dir_memo`); neither outlives the call, so an edited or added
file is always seen. Everything that makes a call's answer depend on its entry stays per
call: `loaded_paths`, `resolved`, `in_progress`, `user_files`, `errors`, the seeds of
explicitly loaded files, dependency-grant claims, the reachability walk, `keep`, the sort and
phase 2. A cached parse failure is reported again by every call (the `[lib]` stderr note, the
`strict_parse` error, or `load`'s `path:line: msg`).

`MARCH_NO_RESOLVER_CACHE=1` gives a call a private table instead: the uncached behaviour, for
equivalence checks and bisecting. Not a CAS key input, since the output is the same.

## Audit (step 0)

What parse and `desugar_module ~is_entry:false` read besides the source text:

- **Parse** (`Parse.module_`): the filename (into every span) and the `.spans` sidecar. The
  lexer and token filter state is per parse; `Errors.take_parse_error_extra` is cleared at
  the start of each parse.
- **Desugar** process-wide inputs, all in `desugar_env_key`: `Desugar_migrate_check.enabled`,
  `Desugar_endpoints.{emit_runner, baselines, expand_labels, topology_protocols}`,
  `Desugar_migrate_derive.{baseline, rollback_baseline, baseline_tys, consented_drops}`,
  `Desugar_simulation.baseline`; and `Desugar_actor_names.is_stdlib_file` applied to the
  file, in the per-file key. A value `Marshal` refuses gives a fresh key per call (caching off
  for desugar) rather than a stale AST.
- Reset per desugar, so not inputs: `Desugar_derive.reset_salt_counts`, the alias table,
  `own_check_module`, `expr_err_ctx`, `Refine_msg.begin_pass` (it only resets the set of files
  purged in this pass).
- Synthetic span counters (`Desugar._synth_counter`, `Desugar_derive._synthetic_span_counter`)
  only need to be unique in a process; a cached AST keeps its first numbers.
- Desugar's **outputs** to globals (`Refine_msg.table`, `Desugar_migrate_derive.report` and
  friends, `Desugar_endpoints.{emitted, step_spans}`, `Desugar_simulation.report`) are never
  reset by any caller, so skipping a repeat desugar leaves what the first desugar wrote; a
  repeat wrote the same entries again (or prepended duplicates that `assoc` reads ignore).
- The resolver passes no error context, so a desugar error raises `ParseError`; nothing is
  stored for a parse that raised, and the next call raises again.

## Tests

`test/test_compiler.ml`, suite `resolver`, five `file cache:` cases: two entries (and a
`strict_parse` call) give the uncached result, compared with synthetic spans normalised, and
the cached run parses less; a changed file is re-read; a changed sidecar is applied; a parse
error is reported on every call in tolerant mode (same stderr note), under `strict_parse`,
and through an explicit import; a newly added file (in a new subdirectory) is discovered.
Proved red: reusing an entry without its digest check fails the change and sidecar cases;
returning a perturbed AST on reuse fails the equivalence case.

## Check-output oracle

`march check` stdout+stderr and exit code with the cache on vs `MARCH_NO_RESOLVER_CACHE=1`, one
private `HOME`: byte-identical on every target.

| target | files | exit | cache on | cache off |
|---|---|---|---|---|
| forgepm `lib/` | 77 | 1 | 9.1 s | 19.3 s |
| forgepm `config/` | 4 | 1 | 5.9 s | 6.3 s |
| bastion `lib/` (0.3.1, the version forgepm pins) | 79 | 1 | 9.1 s | 19.9 s |
| conduit `lib/` | 43 | 1 | 9.9 s | 16.7 s |
| depot `lib/` | 32 | 1 | 9.3 s | 14.3 s |
| march_doc `lib/` | 10 | 1 | 7.4 s | 9.6 s |

Also identical: `demo_app/` (the app, tetris, tetris_logic), `examples/lab_app`,
`examples/topology_app`, `forge/test/fixtures/reconcile_app`, and `test/imports/` (the top
level and 14 case directories, including `test_sibling_parse_error` and `tq_ctor`).

Proved red: a build that drops the last declaration of a reused module gives a different
forgepm output (an extra `unused_import` warning, an `Unknown module` error) with the cache on.
On a 10-file project the same perturbation stayed green, because `run_check_cmd` keeps the
first copy of each module and the first call reuses nothing; the large targets are the ones
that exercise reuse.

## Timing

forgepm, `march check` over its 77 `lib/` files (`MARCH_LIB_PATH` from `forge check`, one
private `HOME`, `MARCH_STDLIB` pinned), merge base vs this branch, run alternately twice, load
average about 9:

| compiler | run 1 | run 2 | output |
|---|---|---|---|
| merge base (`6901f711d`) | 83.0 s | 82.0 s | identical |
| this branch | 9.0 s | 8.8 s | identical |

`MARCH_NO_RESOLVER_CACHE=1` (19 s) is still faster than the base: within one call each file
is read once and `find_file`'s fallback scan uses the `mod` lines instead of re-reading the
library. Reading every discovered file to digest it did not show up in the measurements, so
there is no `(size, mtime)` pre-check.

## No-regression runs

- `scripts/run-tests.sh` (full, z3 present): all suites passed.
- `scripts/oracle-base.sh ir types` against `6901f711d`: IR identical over 537 programs;
  core AST identical over 1103 fixtures, diagnostics identical over 13620 lines.
- `scripts/determinism-oracle.sh`: deterministic across 33 programs × 4 conditions.
