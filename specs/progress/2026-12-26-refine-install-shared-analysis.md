# Refinement stage on a large application, third round: the reflection analysis ran four times (2026-12-26)

Follow-up to `specs/progress/2026-12-25-refine-stage-fixed-work.md` (PR #1681) and
`specs/progress/2026-12-23-refine-second-pass-reuse.md` (PR #1657). Same method: profile
first, remove repeated work, change no diagnostic.

## Profile (before the change)

forgepm `0ace563`, z3 4.16.0, 4-core Linux VM, `main` `b8d14ad2`. The compile is the command
`forge build` runs (`--compile --hot-reload Forgepm ...`, with `--check` added to stop after the
front end), after a body edit in `name_policy.march`, with a warm VC cache. `march check` is the
command `forge build` runs beside it.

The stage was larger than round 2 left it: 8.4 s, not 5.9 s. `main` gained reflection work
between the two rounds (Int loops reflected, the metric search), and with it
`Refine_reflect.install` went from 0.5 s to 1.3 to 1.5 s per pass.

**Per pass and phase** (`MARCH_REFINE_PROF=1`, wall seconds, phases under 0.1 s left out):

| phase of `check_module_pass` | compile, pass 1 | compile, pass 2 | `march check`, pass 1 | `march check`, pass 2 |
|---|---|---|---|---|
| `diverges_conflicts` (builds the termination graph) | 0.58 | 0.00 | 0.50 | 0.00 |
| `Refine_reflect.install` | 1.30 | 1.48 | 1.33 | 1.31 |
| lemma gates L1 to L3, L5 and the lemma manifest | 0.17 | 0.16 | 0.19 | 0.12 |
| `collect_all_defs`, parameter tables, signatures | 0.14 | 0.15 | 0.14 | 0.12 |
| `gate_unverified_posts_ih` | 0.88 | 0.51 | 0.84 | 0.46 |
| `gate_elem_returns` | 0.66 | 0.03 | 0.45 | 0.03 |
| final walk | 0.81 | 0.83 | 0.85 | 0.79 |
| **total, all phases** | **4.9** | **3.5** | **4.7** | **3.2** |

The first pass's gates hold the three interpreter environments (about 0.3 s each), which is
why they are larger than the second pass's.

**Solver against the OCaml side.** As in round 2: 3 753 discharges, 306 decided without a
query, 3 447 VC-cache hits (2 630 stage 1, 817 stage 2), 0 misses, 0 solver calls. The
discharge path is 0.25 s of the stage.

**By owner of the body** (`visit <file>` of `MARCH_REFINE_PROF`: every visit of a leaf
declaration in the gates and the final walk, both passes):

| bodies | visits | compile, seconds | `march check`, seconds |
|---|---|---|---|
| stdlib | 17 885 | 0.82 | 0.62 |
| dependencies (bastion, depot, conduit, silo, beacon, ...) | 5 186 | 0.64 | 0.60 |
| the project | 3 106 (3 210 in `march check`) | 0.15 | 0.12 |

So 1.6 s of the 8.4 s is inside bodies, as in round 2. The rest is work done once per pass
over the whole program, whoever owns the code.

**Where the OCaml time went** (`gdb` stack samples every 15 ms with the source line of each
frame, 1 467 samples inside the stage over three runs; a function's share includes its callees):

| what | share | note |
|---|---|---|
| `Refine_reflect.install` | 34.4% | see below |
| of which `Refine_reflect.analyze`, four calls | 20.1% | two per `install`: the optimistic run that finds `termination_wanted`, then the real one. They differ in one input, the certificates |
| of which `lambda_calls_partial` | 6.0% | for every lambda of every specialised call site, a scan of every site of the program |
| polymorphic `compare` (C) | about 18% | spread over span-keyed and string-keyed `Hashtbl` lookups everywhere; no single caller above 1.5% |
| `Eval.eval_module_env` | 9.4% | three interpreter environments, first pass only (unchanged, see the todo) |
| `Refine_term.analyze` | 5.7% | first pass only (6.9% with the rest of `diverges_conflicts`) |
| `Refine_resolve.resolve_call_gen` | about 6% | a string built and hashed per enclosing prefix and per `use` |
| `Refine_param.compute_safety` | 2.3% | |

## The change

Nothing here skips a body, a query or a diagnostic.

1. **`Refine_reflect.install` analyses once for both certificate tables**
   (`Refine_reflect.analyze_multi`). A certificate decides one thing in `analyze`: whether a
   recursive unit gets its R2 event. Everything before that reads no certificate: the walk
   over the declarations, captures, specialisation parameters, every other event of every
   unit, the dependencies. That part now runs once per `install`. A recursive unit's event
   list holds a placeholder at the position of its R2 event (`r2_pending`), and each
   certificate table resolves it (`resolve_r2`) before the part that depends on it (the two
   fixpoints, the reasons, the lemma rules, the specialised call sites, the rows) runs, once
   per table, the real table last. `analyze` is `analyze_multi` with one table, so
   `--reflect-report` reads the same function.
   The tables an analysis exports are left by the last run, as before. The two the dependent
   part writes without resetting (`spec_sites`, `specialised`) are reset at its start.
2. **`lambda_calls_partial`** tests a lambda against the call sites that can stop the
   program, listed once per `install`, instead of every site of the program. The tables it
   reads are complete when `analyze` returns.
3. `partial_ok` is computed once per unit and analysis (it was asked twice).

4. **`Refine_resolve.resolve_call` remembers which key a name resolves to**, per scope
   (module path, `use`s, aliases), for the table last asked about. The walk asks for the same
   few names again and again, and an operator or a builtin misses at every enclosing prefix.
   Only the key is kept; the value is read every time, because the gates replace values while
   they run. A table passed to it is built fresh and then has keys replaced or added, never
   removed, so its identity and length fix its key set. `Refine_param.key_tbl` is reset and
   refilled in place, so `resolve_call_gen` itself remembers nothing. Local names are asked
   first, every time, outside the memo.

## Checks that the reuse is exact

`MARCH_REFLECT_ANALYZE_CHECK=1` (or `Refine_reflect.analyze_self_check`) makes `install` also
run the two analyses separately, as it did before, and fail if the rows of either or any
exported table differ (`analysis_tables`: `partial_units`, `fail_call_spans`, `fn_captures`,
`Refine_term.capture_params`, `spec_params`, `spec_sites`, `specialised`, `revealable`,
`lemma_blocked`, `proof_blocks`, `lemma_value_uses`). `MARCH_REFLECT_PERTURB=analyze-share-certs`
is its RED control: every table after the first is given the first one's rows.

`MARCH_REFINE_RESOLVE_CHECK=1` (or `Refine_resolve.resolve_check`) resolves every remembered
name again and fails if the key differs. Shown RED by hand with the scope left out of the
memo: it stopped at `eq`, and without the check 172 lines of forgepm's diagnostics changed.

## Results

forgepm, body edit, warm caches, `main` `b8d14ad2` against this branch. Each compiler is built
in its own worktree with `MARCH_STDLIB` pinned to its tree; one warm-up round was discarded,
then six rounds, base and new alternating and the order flipped each round (base, new, new,
base, ...). Median, range in brackets, and the median of the per-round differences:

| | before | after | difference within a round |
|---|---|---|---|
| `refine` stamp of the compile (`--check --timings`) | 9.11 s (8.14 to 9.93) | 7.44 s (6.78 to 8.63) | 1.64 s (0.86 to 2.34), 6 of 6 faster |
| front end of the compile, wall (`--check`) | 20.3 s (19.0 to 22.0) | 18.2 s (17.5 to 20.7) | 1.5 s (0.8 to 3.2) |
| `march check`, wall | 20.6 s (19.9 to 26.7) | 19.3 s (18.1 to 21.5) | 1.8 s (0.7 to 5.2) |
| `forge build`, wall | 34.8 s (30.7 to 39.7) | 31.3 s (30.5 to 33.5) | 3.7 s (0.0 to 6.7) |

Read the last row with care. The change removes about 1.7 s from each of the two processes
`forge build` runs side by side, so it cannot save more than that of the build's wall time.
The machine got faster during the six rounds (the base's `forge build`: 37.8, 39.7, 35.8, 33.7,
31.4, 30.7 s in run order), and the rounds where base ran slow carry the larger differences.
The last two rounds, on a quiet machine, differ by 0.0 and 0.7 s. The stamp is the number to
trust: it moved in every round.

The machine was also slower during these rounds than when the profile was taken (the base's
stamp: 9.1 s here, 8.4 s in the profile run). Same compiler, same inputs.

Per pass after the change (same timers, one quiet run of the compile, total 6.75 s against
8.45 s before): `Refine_reflect.install` 0.77 s and 0.73 s (was 1.30 and 1.48); the other
phases as before (`diverges_conflicts` 0.55, `gate_unverified_posts_ih` 0.79 and 0.42,
`gate_elem_returns` 0.56, the final walk 0.88 and 0.73). The discharge counts are the same on
both sides (3 753, all answered by the cache or without a query).

The table compares `main` with items 1 to 3. Item 4 came after it and was measured against
the commit before it, on the same machine at a slower time of day (`MARCH_REFINE_PROF`'s stage
total, six alternating rounds): 9.03 s (7.66 to 9.66) to 8.64 s (7.53 to 9.31), median
difference within a round 0.43 s (0.05 to 1.13), faster in all six.

## Guards

- `scripts/oracle-base.sh refine types ir` against `b8d14ad2`: refine IDENTICAL (13 386
  lines over 725 fixtures), types IDENTICAL (core AST over 1 208 fixtures, 13 196 diagnostic
  lines), ir IDENTICAL (656 programs).
- The refine oracle was shown RED on a deliberate perturbation first-hand: with
  `MARCH_REFLECT_PERTURB=analyze-share-certs` (the real analysis given the optimistic one's
  rows, the mistake a shared analysis can make) it reported `refine: CHANGED`, 2 900
  differing lines, exit 1.
- `MARCH_REFLECT_ANALYZE_CHECK=1 scripts/oracle-base.sh refine`: IDENTICAL, so on every fixture of
  the corpus the shared analysis gave what two separate ones give (a difference fails the check).
- forgepm, base against new: the compile's front-end output (399 lines of diagnostics) is
  byte-identical with a warm VC cache; so is the run with `MARCH_REFLECT_ANALYZE_CHECK=1`,
  where both passes compared the shared analysis with two separate ones.
- `test/test_refinecheck.ml`, group `refine-pass-memo`, new case "install's two analyses share
  their first part and agree with two separate ones": the comparison runs once per pass on a
  fixture whose optimistic and real analyses differ, and with
  `MARCH_REFLECT_PERTURB=analyze-share-certs` it fails with the difference (the RED control).

## Left open

- **The second pass**, about 2.5 s of the 6.75 s stage behind a first pass of about 4.2 s:
  `specs/todos/2026-12-23-refine-late-certificate-reruns-whole-check.md` (numbers updated).
  Keeping metric certificates between builds would make one pass enough. A design that proves
  each seeded certificate instead of trusting it, with the numbers, is now in
  `specs/todos/2026-12-25-refine-metric-certificates-across-builds.md` for a decision.
- **Three interpreter environments in the first pass**, now about 0.8 s of the stage:
  `specs/todos/2026-12-25-refine-first-pass-builds-three-interpreter-environments.md` (where
  the time inside one build goes is added there).
- **The certificate-free part of the reflection analysis still runs once per pass**:
  `specs/todos/2026-12-26-refine-reflect-analysis-once-per-check.md`.
- **Lookups**: polymorphic `compare` is about a fifth of the stage, spread over span-keyed
  tables:
  `specs/todos/2026-12-26-refine-span-keyed-lookups.md`.
- The stdlib-body skip still skips nothing on forgepm
  (`specs/todos/2026-12-23-refine-stdlib-skip-never-engages-with-dependency-metrics.md`); the
  stdlib's bodies are 0.6 to 0.8 s of the stage over both passes.
