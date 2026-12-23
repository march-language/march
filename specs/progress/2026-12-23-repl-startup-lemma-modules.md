# `[P0]` 2,700 stdlib lemmas made every `march` run slower; the stdlib doctest step timed out (2026-12-23)

`main` went red at `30e07b1c0` (PR #1639): CI job `conformance`, step "Check stdlib `march>`
doctests", ran into its 15-minute limit. No doctest failed. From the two CI logs:

| phase of `scripts/check-stdlib-doctests.py` | `18539265a` (before) | `30e07b1c0` (#1639) |
|---|---|---|
| 87 REPL sessions | 294.5 s | 387.0 s |
| 150 example programs + 3 browser examples | 308.8 s | 521.8 s |
| total | 603 s | 909 s (limit 900 s) |

So the larger part was not the REPL. It was the example programs: each one is a plain
`march file.march` run with its own empty `HOME`.

## Mechanism

#1639 added four stdlib modules that hold only lemmas: `ValueLaws` (1051 lemmas), `GeneralLaws`
(880), `UnrestrictedLaws` (611) and `DenialLaws` (157). The stdlib has about 2,800 lemmas now;
it had about 130. Four pieces of code did work proportional to (lemmas) x (something else that
also grew), which nobody noticed at 130:

1. **`Eval.eval_decl`, `DMod` arm (`lib/eval/eval.ml`).** A module ends by exporting its own
   names under the `Mod.` prefix. `is_own_key` was asked for every binding of the whole
   interpreter environment (8,728 bindings, was 5,505) and walked the list of the module's own
   names each time, building a `n ^ "."` string per step: about 8 million string compares for a
   1000-lemma module. Paid by every REPL start (`[timing] eval_decls`) and by every interpreted
   run (`eval_module_env`).
2. **`Refine_post.gate_unverified_posts_ih` (`lib/refinecheck/refine_post.ml`).** A lemma returns
   `{Unit | P}`, so every lemma is a pending item of the postcondition gate. For each pending
   item, each round rebuilt the name list of all pending items and walked the item's body again.
3. **`Refine_check.check`, the lemma table loop (`lib/refinecheck/refine_check.ml`).** Per lemma:
   a fold over every signature in `defs` to find the lemma's return predicate, a scan of
   `lemmas_q` for its qualified name, a fold over `lemma_call_sites`, and later a scan of
   `lemma_rows`.
4. **`Typecheck_builtins.file_is_stdlib`.** `List.mem` over about 150 stdlib paths that share a
   long prefix, called per name lookup by the termination graph and the reflection pass.

Items 2 to 4 run in the `refine` stage of every compile and every interpreted run, for a program
with no refinement in it.

## Fix

Each scan became a table built once. No decision changed:

- `is_own_key` looks the key, and each dot-ended prefix of it, up in a hash set of the own names.
  It accepts exactly the same keys as the old walk (a declared name `n`, or `n.rest` with `rest`
  not empty), and the export list keeps its order.
- The gate keeps one name set per round and the list of names each definition calls (memoised by
  the definition's physical identity). `eligible` and `calls_pending` ask the same question of
  the same names as before; the names of a round were already fixed for the whole round.
- The lemma loop finds candidates by a structural key (the predicate's hash, the definition's
  name span, `(file, qualified name)`) and still picks among them with `==`.
- `file_is_stdlib` keeps the path list as a set, rebuilt when the list is replaced.
- Also: `Repl.maybe_precompile_stdlib` takes the stdlib content hash the caller already computed
  (`?content_hash`). The hash marshals the whole stdlib AST (0.17 s), and a REPL start did it
  twice.

Lemma declarations are still typechecked, checked and bound exactly as before. Nothing was
erased or skipped, and no doctest was moved or disabled.

## Numbers

All on one 4-core container, three alternating rounds, z3 4.16.0 on PATH as in CI.
"before" is `18539265a`, "#1639" is `30e07b1c0`, "fix" is this change.

One warm `echo '1 + 1' | march repl` session:

| | before | #1639 | fix |
|---|---|---|---|
| `[timing] tc_env cache hit` | 0.41 s | 0.55 to 0.61 s | 0.56 to 0.64 s |
| `[timing] eval_decls` | 0.43 to 0.49 s | 0.96 to 1.12 s | 0.22 to 0.31 s |

`scripts/check-stdlib-doctests.py --check` on 8 files (string, simd, vault, uri, stats, seq, set,
result), `MARCH_JOBS=2`, caches warm (rounds 2 and 3):

| | before | #1639 | fix |
|---|---|---|---|
| 8 REPL sessions | 61.2, 60.6 s | 73.0, 65.4 s | 70.7, 60.6 s |
| 8 example programs | 18.4, 17.9 s | 32.5, 27.5 s | 21.9, 25.1 s |
| `eval_decls`, mean per session | 0.52 s | 1.23 s | 0.26 s |

`march hello.march` with an empty `HOME` (what an example program does), by `--timings` stage:

| | before | #1639 | fix |
|---|---|---|---|
| stdlib typecheck (`infer`) | 3.4 to 3.9 s | 4.6 to 5.3 s | 4.4 to 6.2 s |
| after typecheck (lemma erasure, interpreter set-up, run) | 1.4 to 1.7 s | 1.5 to 1.6 s | 1.1 to 1.3 s |

Without z3 on PATH the `refine` stage is not cached and the gap was larger: a warm hello-world
run took 3.4 to 3.9 s before, about 7 s after #1639, and 3.9 to 4.4 s with the fix (`refine`
stage 1.7 s, 5.4 s, 2.7 s).

## What is left, and why the CI budget moved

What remains is the larger stdlib itself, not a scan: the cold stdlib typecheck is about 1.2 s
longer per run (45 % more AST, 5.2 MB to 7.5 MB marshalled), and the cached type environment a
REPL session loads grew from 13.9 MB to 20.5 MB (0.17 s). Each of the 150 example programs pays
the cold typecheck, because the script gives each its own `HOME`.

The step ran 9.7 to 13.1 minutes before #1639, so it was already within two minutes of its
15-minute limit on a slow runner. With the remaining inherent cost on top, the limit is 20
minutes now (`.github/workflows/ci.yml`). Follow-ups:
`specs/todos/2026-12-23-repl-startup-tcenv-cache-size.md` and
`specs/todos/2026-12-23-doctest-programs-cold-stdlib-typecheck.md`.

## Evidence that behaviour did not move

- `scripts/oracle-base.sh refine types` against `30e07b1c0`: see the PR body for the result. It
  was first shown to go red on a deliberate change (lemma admission forced to `false`).
- The IR oracle hashes emitted LLVM and never runs `lib/eval/`, so it says nothing about the
  interpreter edit. The evidence there is the `eval`, `stdlib` and `stdlib_march` suites and the
  full doctest run.
