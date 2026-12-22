# A7: the capability closure is answered on demand, not re-solved per module (2026-12-22)

Package A7 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md` (§4.1). Audit behind it:
`specs/plans/audits/2026-12-21-typecheck-audit.md` (E1).

## What was slow

`check_module_needs` (`lib/typecheck/typecheck_caps.ml`) built `trans_closures = lazy
(fn_transitive_capability_closures_tbl env)` once per call. Each module with a capability-bearing
import forced it, and each force ran `Cap_rows.solve` over the whole program: every reference edge
of every function, re-resolved on each of 1 to 7 passes until nothing changed. E1 measured it at
about 80% of typecheck time on forgepm (96 solves in the check, 87 in the compile, about 0.11 s
each).

## Step 1: counts

Counted with `MARCH_CAP_SOLVE_STATS=1` (kept; see below) and a temporary probe in `Cap_rows.solve`:

| input | closure requests | distinct table generations | lookups made |
|---|---|---|---|
| `march check stdlib/*.march` | 13 | 13 | 0 |
| `march --compile stdlib/dataframe.march` | 12 | 12 | 0 |

Every request saw tables no earlier request had seen, because a module records its functions
before the next module asks. So a memo keyed on a table generation saves nothing, and the plan's
other option, an incremental solve, was taken, in demand-driven form. In both runs every solve was
also wasted: the import's used-name set was empty, so no name was ever looked up.

forgepm was measured after the merge, once the session was allowed to reach forgepm.org: see
"forgepm" under Timings.

## What changed

- `Typecheck_env.cap_solve_generation`, bumped by `cap_tbl_replace` / `cap_tbl_remove`. Every
  write to the four tables the solve reads (`fn_scopes`, `module_scopes`, `own_cap_closures`,
  `fn_refs`) now goes through them; all writers were in `typecheck_caps.ml`.
- `Typecheck_caps.closure_view`: a snapshot of the four tables, taken when `check_module_needs`
  first needs a closure (when the old lazy solve ran), answering `closure_find view key` with what
  `Hashtbl.find_opt (fn_transitive_capability_closures_tbl env) key` returned, entry for entry. It
  walks only what `key` reaches (Tarjan, one value per strongly connected component), using that
  `Cap_lattice.cap_subsumes` is ancestor-or-equal in a tree, so the fixpoint value is
  `normalize (sort_uniq (own caps of everything reached))`. It reproduces the solve's three
  storage rules: a value equal as a set to the own caps keeps the own list; a key with no refs
  keeps its own caps; a refs-only key is present only when its value is non-empty.
- The one case where the old solve's answer depends on hash-table iteration order (a reference
  that resolves to a refs-only key, and to some other key without it) is detected on every edge
  walked; the view then falls back to the full solve.
- The view is reused while the tables are the same physical tables at the same generation.

## Tests

- `test/test_compiler.ml`, "Check 4 sees functions of earlier modules (A7)": `Mid` imports `Base`
  (so Mid's Check 4 snapshots before Mid's functions are recorded), `Top` imports `Mid`. A view
  reused regardless of generation (keyed on nothing, or on the tables' identity) answers `Top`
  from Mid's snapshot, finds no entry for `Mid.mid_greet`, falls back to Mid's whole `needs`, and
  fails two rows ("Expected false, Received true"); keyed on the generation it passes. The test
  also passes on main.
- `MARCH_CAP_MEMO_VERIFY=1` makes every view also run the full solve and fail on the first
  lookup that disagrees. Run under it, all green: `run_cap_conformance` (495 tests),
  `run_authority` (78), `run_captures` (202), `run_dep_grants` (76, through its dune alias, which
  stages the stdlib the forge cases need), and the new test.
- `run_errors`: 54 failures here, all from z3 being absent in this container. The same 54 cases on
  main fail 53 the same way; the 54th, "style allowlist is current", fails only because
  `lemma_unproved_call_1`, which needs z3, could not run. CI has z3.

## Oracle

`scripts/oracle-base.sh types` against the merge-base (f9ef5da485): TIER1 core AST identical
(1191 fixtures), TIER2 diagnostics identical (16671 lines).

Red checks, in a scratch worktree:
- every `closure_find` returning `None` (Check 4 then falls back to the importee's whole `needs`):
  the oracle stayed IDENTICAL, while the new test failed. The oracle's corpus makes no Check 4
  lookup at all (the in-repo programs counted above make none either), so it cannot see this
  path. The new test and the verify-mode suites are what cover it.
- `cap_tbl_replace` dropping every write: TIER1 changed (7 fixtures), TIER2 changed (140 lines).
  The oracle does see these tables.

## Timings

### forgepm

The corpus E1 measured. The two invocations `forge build` makes, captured with an argv shim and run
as recorded (same `MARCH_LIB_PATH` and `MARCH_DEP_GRANTS`):

```
march check <116 app files>
march --compile -o <out> --hot-reload Forgepm --signing-pubkey <key> --ffi-c native/oidc_rs256.c lib/forgepm.march
```

- old = `ab380662` (main as merged into this branch), new = `3c6856c6` (the PR head); `git diff`
  between them is exactly this change.
- Each iteration changes one string literal in `lib/forgepm/web/pages.march`, so no cache can
  answer (E1's method).
- Old and new alternate which runs first; 5 iterations; warm private `HOME`; 4-core container.
- z3 4.16.0 came from the `z3-solver` wheel; the dependencies' `cap verified` modules need it.
- Every run exited 0.

Wall time; CPU time matched within 0.1 s:

| command | old (5 runs) | new (5 runs) | median old → new |
|---|---|---|---|
| `march check` | 33.9–36.5 s | 20.0–22.2 s | 35.3 → 21.8 s (−13.5 s, −38%) |
| `march --compile` | 53.5–54.3 s | 40.0–43.4 s | 53.7 → 42.7 s (−11.0 s, −20%) |

E1 expected 33% of the check's CPU and 27% of the compile's.

On forgepm, the check's diagnostic output is identical old vs new. Under `MARCH_CAP_MEMO_VERIFY=1`:

| run | views | lookups | fallbacks to the full solve |
|---|---|---|---|
| check | 96 (E1 counted 96 solves) | 2692 | 0 |
| compile | 88 (E1: 87) | 2612 | 0 |

No lookup disagreed with the full solve.

At main `874e6958` (and its parent `53ece764`) forgepm no longer typechecks, with old and new
binaries alike: `lib/forgepm/http/client.march:249`, `:255` and `:261`, "expected `String` but got
`Option(String)`". A change on main after `ab380662` causes it, not this one.

### In-repo

Every in-repo input makes 12 to 13 closure requests per run, all from the stdlib's own modules,
and no lookups, so the saving is those solves.

CPU spent on closures, one process, measured with `Sys.time` in a scratch build that also ran the
old full solve on every request (3 runs of the check, 1 of the arena check):

| input | old full solves | new views + lookups |
|---|---|---|
| `march check stdlib/*.march` | 0.232 / 0.243 / 0.264 s | 0.007 / 0.007 / 0.008 s |
| `march --check examples/http_arena.march` | 0.319 s | 0.012 s |

Whole-process timings, old (main at f9ef5da485) and new binaries alternated, each from its own
tree, private warm HOME, 4-core shared container. Medians:

| command | runs each | old | new |
|---|---|---|---|
| `march check stdlib/*.march` (user CPU) | 12 | 2.755 s | 2.740 s |
| `march check stdlib/*.march` (wall) | 6 | 3.25 s | 3.21 s |
| `march --check examples/http_arena.march` (wall) | 6 | 2.90 s | 2.83 s |
| `march --compile --opt 0` of http_arena, unique trailing comment per run (wall) | 6 | 2.63 s | 2.92 s |

The whole-process differences are inside this machine's run-to-run noise (spread up to 1 s); the
saving here is about 0.25 to 0.3 s of CPU per run.

## Risks

- A future write to one of the four tables that skips `cap_tbl_replace`/`cap_tbl_remove` only
  affects reuse of a view at an unchanged generation, which a pass-2 run almost never hits; the
  snapshot itself is a copy. `MARCH_CAP_MEMO_VERIFY=1` catches a disagreement either way.
- The view's equality with the full solve rests on `cap_subsumes` being ancestor-or-equal in a
  tree. A lattice change that breaks that would show up under verify mode.
