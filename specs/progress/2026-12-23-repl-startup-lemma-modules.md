# The stdlib doctest step after the lemma expansion: REPL start-up and cold example programs (2026-12-23)

PR #1639 added about 2,700 lemmas in four lemma-only stdlib modules (`ValueLaws`, `GeneralLaws`,
`UnrestrictedLaws`, `DenialLaws`). CI's "Check stdlib `march>` doctests" step
(`scripts/check-stdlib-doctests.py --check`, 15-minute limit) went from 603 s to 909 s and timed
out on `main`. From the CI logs:

| phase | `18539265a` (before) | `30e07b1c0` (#1639) | `fb04d939` (gate fix) |
|---|---|---|---|
| 87 REPL sessions | 294.5 s | 387.0 s | 292.4 s |
| 150 example programs + 3 browser examples | 308.8 s | 521.8 s | 348.9 s |

The larger part was the refinement stage, which every run pays.
`specs/progress/2026-12-23-postcondition-gate-rescans.md` (commit `4e0390b6`) fixed it while this
work was in progress, and `main` went green again. But only on a normal runner: the first CI run
of this branch got a runner on which untouched steps took 1.3 to 1.55 times as long (the
conformance corpus 573 s against 449 s), and the doctest step, 642 s on `main`'s passing run,
was killed at 15 minutes again. This entry is what was left to take out of the step.

## Changes

1. **Example programs share one warmed stdlib cache (`scripts/check-stdlib-doctests.py`).** Each
   example runs with its own temporary cwd and `HOME`. With an empty `HOME` it parsed and
   typechecked the whole stdlib again: about 5 of the 6.5 s a small example takes, 150 times.
   Now one warm-up program fills a `.cache/march` (the stdlib AST and type-environment caches,
   keyed by the compiler's identity and the stdlib's content), and each example's private `HOME`
   gets a link to that one directory. Nothing else is shared: an example still cannot see
   another's files or CAS. The warm-up is checked like an example (exit code, error headers,
   output), so a stdlib that no longer typechecks fails there, with its diagnostics, and not
   behind a cache hit. Checked red both ways: a wrong `output` block still fails its example, and
   a failing warm-up is reported as a failure.
2. **`Eval.eval_decl`, `DMod` arm (`lib/eval/eval.ml`).** A module ends by exporting its own
   names under the `Mod.` prefix. `is_own_key` was asked for every binding of the whole
   interpreter environment (8,728 bindings, was 5,505) and walked the list of the module's own
   names each time: about 8 million string compares for a 1000-lemma module. Per-declaration
   timing of one REPL start: `GeneralLaws` 0.183 s, `ValueLaws` 0.159 s, `UnrestrictedLaws`
   0.131 s; after the fix 0.028 s, 0.034 s, 0.018 s. Now a set lookup per dot of the key, with
   the same answer for every key. The hunk is byte-identical to the one in PR #1657
   (`specs/progress/2026-12-23-eval-module-export-scan-quadratic.md` there), found independently,
   so the two merge cleanly in either order.
3. **The REPL hashed the stdlib AST twice per start (`lib/repl/repl.ml`).**
   `Repl.stdlib_content_hash` marshals the whole stdlib AST (0.17 s now, 0.12 s before #1639).
   `run_simple` computed it, then `maybe_precompile_stdlib` computed it again. It takes
   `?content_hash` now.

Lemma declarations are still typechecked, checked and bound exactly as before. No doctest was
skipped, split out or disabled, and the CI limit stays at 15 minutes.

## Numbers

One 4-core container, z3 4.16.0 on PATH as in CI. "before" is `18539265a`, "main" is `fb04d939`,
"fix" is this change on top of `main`.

The whole step, all of `stdlib/`, 4 at a time (2258 doctests run and 0 failed in every run):

| | main | fix, items 2 and 3 only | fix, run 1 (cold prelude) | fix, run 2 |
|---|---|---|---|---|
| 87 REPL sessions | 191.0 s | 196.4 s | 238.3 s | 175.0 s |
| 150 example programs + 3 browser examples | 338.0 s | 327.2 s | 153.3 s | 139.7 s |
| step, wall | 530 s | 524 s | 392 s | 315 s |
| `eval_decls`, summed over the 87 sessions | 85.2 s | 21.0 s | 19.5 s | 18.1 s |

Item 1 is what moves the step: the example programs take 140 to 153 s, down from 327 to 338 s.
Items 2 and 3 save about 0.9 s of CPU per session, 76 s in all, which is 19 s of wall at four
sessions at a time; one run's noise on this machine is larger than that (175 to 238 s for the
same sessions), so it does not show in the step total. It shows per session:

One warm `echo '1 + 1' | march repl` session, three alternating rounds:

| | before | main | fix |
|---|---|---|---|
| `[timing] tc_env cache hit` | 0.47 to 0.54 s | 0.61 to 0.81 s | 0.58 to 0.78 s |
| `[timing] eval_decls` | 0.52 to 0.68 s | 1.09 to 1.55 s | 0.23 to 0.32 s |
| `[timing] precompile` | 0.12 to 0.16 s | 0.20 to 0.28 s | 0.05 to 0.06 s |
| whole session, wall | 1.51 to 1.58 s | 2.24 to 3.00 s | 1.24 to 1.28 s |

`scripts/check-stdlib-doctests.py --check` on 8 files (string, simd, vault, uri, stats, seq, set,
result), `MARCH_JOBS=2`, rounds 1 / 2 / 3, items 2 and 3 only:

| | before | main | fix |
|---|---|---|---|
| 8 REPL sessions | 62.7 / 51.0 / 48.9 s | 66.5 / 55.5 / 53.9 s | 55.4 / 50.5 / 50.4 s |
| `eval_decls`, mean per session | 0.53 / 0.41 / 0.41 s | 1.14 / 0.97 / 0.95 s | 0.23 / 0.21 / 0.20 s |
| `tc_env cache hit`, mean per session | 0.45 / 0.38 / 0.38 s | 0.62 / 0.53 / 0.52 s | 0.58 / 0.52 / 0.52 s |

One example program (`println("hi")`), private `HOME`: 7.9 s with an empty `HOME`, 1.9 to 2.1 s
with the shared stdlib cache linked in.

## What is still slower than before #1639

The larger stdlib itself: the cold stdlib typecheck is about 1.2 s longer (the marshalled AST
went from 5.2 MB to 7.5 MB), and the cached type environment a REPL session loads grew from
13.9 MB to 20.5 MB. Follow-up: `specs/todos/2026-12-23-repl-startup-tcenv-cache-size.md`.

## Evidence that behaviour did not move

No oracle was run, because none sees these files: the IR, refine and types oracles drive the
compile and check paths, and this change touches the interpreter's module loader, the REPL's
start-up and a CI script. The evidence is the `eval`, `stdlib` and `stdlib_march` suites, the
full stdlib doctest run (2258 run, 0 failed, same counts as `main`), and the two red checks of
the script above.
