# REPL start-up after the stdlib lemma expansion: module export scan, stdlib hash, stdlib-file test (2026-12-23)

PR #1639 added about 2,700 lemmas in four lemma-only stdlib modules (`ValueLaws`, `GeneralLaws`,
`UnrestrictedLaws`, `DenialLaws`). CI's "Check stdlib `march>` doctests" step went from 603 s to
909 s and hit its 15-minute limit on `main`:

| phase of `scripts/check-stdlib-doctests.py` | `18539265a` (before) | `30e07b1c0` (#1639) | `fb04d939` (gate fix) |
|---|---|---|---|
| 87 REPL sessions | 294.5 s | 387.0 s | 292.4 s |
| 150 example programs + 3 browser examples | 308.8 s | 521.8 s | 348.9 s |

The larger part was the refinement stage, which every run pays, and
`specs/progress/2026-12-23-postcondition-gate-rescans.md` (commit `4e0390b6`) fixed it while this
work was in progress: `main` is green again. This entry is what was still slower than before
#1639 after that fix.

## What was left

1. **`Eval.eval_decl`, `DMod` arm (`lib/eval/eval.ml`).** A module ends by exporting its own
   names under the `Mod.` prefix. `is_own_key` was asked for every binding of the whole
   interpreter environment (8,728 bindings, was 5,505) and walked the list of the module's own
   names each time: about 8 million string compares for a 1000-lemma module. Per-declaration
   timing of one REPL start: `GeneralLaws` 0.183 s, `ValueLaws` 0.159 s, `UnrestrictedLaws`
   0.131 s; after the fix 0.028 s, 0.034 s, 0.018 s. Now a set lookup per dot of the key. The
   code is the same hunk as PR #1657
   (`specs/progress/2026-12-23-eval-module-export-scan-quadratic.md` there), found independently,
   so the two merge cleanly in either order.
2. **The REPL hashed the stdlib AST twice per start.** `Repl.stdlib_content_hash` marshals the
   whole stdlib AST (0.17 s now, 0.12 s before #1639). `run_simple` computed it, then
   `maybe_precompile_stdlib` computed it again. It takes `?content_hash` now.
3. **`Typecheck_builtins.file_is_stdlib`.** `List.mem` over about 150 stdlib paths that share a
   long prefix, called per name lookup by the termination graph and the reflection pass: 12 of
   243 stack samples of a hello-world run without z3. Now a set, rebuilt when the list is
   replaced.

Lemma declarations are still typechecked, checked and bound exactly as before. Nothing is erased
or skipped, and no doctest was moved or disabled. The CI limit stays at 15 minutes.

## Numbers

One 4-core container, three alternating rounds, z3 4.16.0 on PATH as in CI. "before" is
`18539265a`, "main" is `fb04d939`, "fix" is this change on top of `main`.

One warm `echo '1 + 1' | march repl` session:

| | before | main | fix |
|---|---|---|---|
| `[timing] tc_env cache hit` | 0.47 to 0.54 s | 0.61 to 0.81 s | 0.58 to 0.78 s |
| `[timing] eval_decls` | 0.52 to 0.68 s | 1.09 to 1.55 s | 0.23 to 0.32 s |
| `[timing] precompile` | 0.12 to 0.16 s | 0.20 to 0.28 s | 0.05 to 0.06 s |
| whole session, wall | 1.51 to 1.58 s | 2.24 to 3.00 s | 1.24 to 1.28 s |

`scripts/check-stdlib-doctests.py --check` on 8 files (string, simd, vault, uri, stats, seq, set,
result), `MARCH_JOBS=2`, rounds 1 / 2 / 3 (the machine was busier in round 1):

| | before | main | fix |
|---|---|---|---|
| 8 REPL sessions | 62.7 / 51.0 / 48.9 s | 66.5 / 55.5 / 53.9 s | 55.4 / 50.5 / 50.4 s |
| sum of the 8 sessions' own times | 104.0 / 83.0 / 80.7 s | 107.0 / 91.5 / 89.8 s | 92.0 / 83.8 / 83.2 s |
| `tc_env cache hit`, mean per session | 0.45 / 0.38 / 0.38 s | 0.62 / 0.53 / 0.52 s | 0.58 / 0.52 / 0.52 s |
| `eval_decls`, mean per session | 0.53 / 0.41 / 0.41 s | 1.14 / 0.97 / 0.95 s | 0.23 / 0.21 / 0.20 s |
| 8 example programs | 17.9 / 13.6 / 13.5 s | 21.5 / 19.1 / 18.4 s | 18.7 / 18.0 / 17.2 s |
| whole run, wall | 81 / 65 / 62 s | 88 / 74 / 73 s | 74 / 69 / 67 s |

The sessions are back at their pre-#1639 time. The example programs are not: each one runs with
an empty `HOME` and typechecks the larger stdlib cold (see below).

## What is still slower than before #1639

The larger stdlib itself: the cold stdlib typecheck is about 1.2 s longer (the marshalled AST
went from 5.2 MB to 7.5 MB), and the cached type environment a REPL session loads grew from
13.9 MB to 20.5 MB. Follow-ups: `specs/todos/2026-12-23-repl-startup-tcenv-cache-size.md` and
`specs/todos/2026-12-23-doctest-programs-cold-stdlib-typecheck.md`.

## Evidence that behaviour did not move

The IR oracle hashes emitted LLVM and never runs `lib/eval/` or `lib/repl/`, so it says nothing
about items 1 and 2. For those: the `eval`, `stdlib` and `stdlib_march` suites and the full
stdlib doctest run. Item 3 answers the same question from a set built from the same list.
