# Refinement checker leaves the stdlib's bodies out of the final walk (2026-11-29)

Every program carries the whole stdlib, and the refinement checker's final walk
(`Refine_check.check_module_pass`, after the prewalk phases: reflection install, lemma
gating, element-return gating, the induction-hypothesis walk, termination planning) visited
every stdlib function body only to file obligations and diagnostics at stdlib spans. The
driver never shows those (`user_diag_file`). `Refine_check.walk_final` now leaves such bodies
out on the plain check/compile path. Depends on `2026-11-29-refine-function-local-counters.md`
(commit A of the PR): without per-function numbering, a skipped body changed the constant names
in every later function's queries.

## Where the skip applies

Only in the final walk, per LEAF decl (every decl that is not a `DMod`/`DDescribe`, numbered
in walk order by `walk_leaves`, which reproduces `visit_decls`' scoping). A leaf is left out
when all of these hold (`lib/refinecheck/refine_check.ml`, `walk_final`, `decl_hidden`):

1. every body in it lies in a hidden file: a stdlib file that is not the entry file
   (`bin/main.ml` `refine_skip_stdlib_bodies`). A derived impl inside a stdlib module carries
   the synthetic `<none>` span, whose diagnostics the driver shows, so it is walked;
2. it comes after the last leaf holding a termination-metric site (`term_sites`, today
   `stdlib/set.march`'s `@[decreases]`): those walks decide certificates;
3. no leaf the walk keeps follows it in its own decl list. The residual-hint throttle
   `unverified_hinted` is once per decl list, so a hidden decl's hint can silence a later
   visible decl's hint. Prelude is unwrapped into the entry module's own list ahead of the
   user's functions, so prelude is always walked; so is everything before a derived impl in a
   stdlib module. (Measured: dropping this rule changes the user-visible diagnostics of the
   test fixture below.)

The walk stays fully on (the driver does not pass the hidden files) under: every
`--refine-report*`, `--refine-audit`, `--termination-report`, `--reflect-report`,
`--reflect-deps`, `--reflect-parity`, `--emit-lemma-manifest`, `--lemma-test`,
`--law-coverage`, `--guarantees`, `--validate-projections`, `--check-migration`, every
suggestion and inference flag (`--refine-suggest*`, `--refine-infer*`), a hot-reload build
(`--hot-reload`: slot hashes fold in the logic hash of every reflected function a proof of
the build unfolded, `Reflect_state.used_logic_hash_of_name` over `check_frontier`, and stdlib
proofs unfold stdlib functions), `MARCH_REFINE_Z3_LOG` / `MARCH_REFINE_Z3_ERRORS` /
`MARCH_REFLECT_DEBUG` / `MARCH_WITNESS_DEBUG`, and a z3 that is missing, broken or not the
pinned version. Inside the checker it is also off under `?audit`, `Refine_term.check_all`,
`Refine_term.infer` and `Refine_term.infer_demand`. Every other caller of `check_module` (the
`march test` pipeline, the LSP, the probes) passes nothing and walks everything.

## What a walked decl could have seen of a skipped one

| state the walk carries | can a skipped stdlib body change it for a later decl or the output? |
|---|---|
| fresh-constant numbering (`ret_ctr`) | no: per function since commit A |
| witness budget (`Witness.wall_budget`) | no: per function since commit A, and restored after the walk, so `Division_safety` sees the same budget |
| VC cache (`<cwd>/.march/cas/vc`, in-process negative cache) | no for verdicts: content-addressed, a skipped body only stops touching its own keys. A user VC textually identical to a skipped stdlib VC would now be asked of z3 instead of read from the entry the stdlib walk just stored; z3's answer for the same text is the same, but a cached counterexample loses any model value containing a newline (`Vc_cache.result_of_string`) |
| obligation ledger | no: skipped entries are at hidden spans; walked code reads the ledger only at its own spans; `report_z3` and `Panic_surface_by_proof` read user spans (a stdlib `cap no_panic` module's errors are at hidden spans); every report that reads stdlib entries turns the skip off |
| diagnostics | no: skipped ones are at hidden spans, and only visible diagnostics suppress others (`Errors.suppress_cascades ~visible`) |
| `unverified_hinted` (once per decl list) | yes, so rule 3 above |
| term verdicts / certificates | no: rule 2 |
| reflection frontier (`check_frontier`) | yes, so off under hot reload and `--reflect-deps`, its only readers |
| z3 query counts, `queried`, solver failure | yes, only in `report_z3`'s warning: off when z3 is unhealthy. One difference remains: when z3 dies or hangs mid-run, "N of M queries got no answer" counts only the queries this run asked, and the skipped bodies ask none (and a stdlib query that would have hung no longer does) |
| memo tables (`abstracts_tbl`, reflection instances, witness environment) | no: pure memos, the same value whoever fills them first |

## Results

Comparisons are commit A against commit B, cold caches, a private HOME per compiler, a fresh
cwd per fixture:

- `--check` and `--check-json` over 1,150 fixtures (`specs/lang/types/{accept,reject}`,
  `specs/lang/refine/reject`, `test/native`, `stdlib`, `test/refine`, `test/refine_audit`):
  all 2,300 outputs (with exit status) byte-identical. (`--check-json` after `--check` in one
  HOME is not served from the check cache: it re-ran the whole pipeline.)
- `scripts/types-oracle.sh` (plain `--check` and `--emit-core-ast`, so the skip engages):
  1,099 fixtures, both tiers identical to the merge base, as commit A's are.
- `scripts/ir-oracle.sh`: baseline with A, check with B, 534 programs emitted, 30 skipped:
  IR identical.
- `--emit-llvm --dump-impl-hashes` over 90 programs (`test/refine*`, every 12th of
  `test/native`, `specs/lang/refine/reject`, `bench/tree_transform.march`): outputs, `.ll` and
  `.hashes` identical (59 emitted).
- Hot reload, `test/native/hcr_smoke.march` (`--hot-reload HcrSmoke`, `--emit-llvm
  --dump-impl-hashes` and `--compile`): `.ll`, `.hashes`, `.schemas.json` and the
  `.hcr_manifest` identical (all 331 `logic=` rows) except its `# cas_hash` line, which hashes
  the compiler executable and differs between any two builds;
  `test/native/hcr_schema_contracts.march`: same output, neither compiler emits.
- The refine oracle runs with `--refine-report`, which turns the skip off, so it says nothing
  about this commit; the coverage-audit rows (`--refine-audit`) likewise.

The skip engages: on hello world the final walk leaves out 3,876 leaves; a cold `--check`
writes 944 VC-cache entries against commit A's 1,151.

Red proofs: `test_refinecheck` `stdlib-body-skip` case 0 fails with the skip disabled; cases
0 and 1 fail with rule 3 dropped. The ir oracle went red (2 differing lines) on a manifest with
one hash zeroed; the types oracle's red proof is in the commit-A note.

## Timing

`--compile --opt 2 --timings`, 7 alternating runs after one warm-up each, a fresh unreachable
`pfn probe_N` per run, a private HOME and cwd per compiler. The machine was shared and
loaded (1-minute load average 27 to 98, median 72), so the absolute numbers are several
times a quiet machine's; the three compilers were interleaved run by run. "Front end" is the
`typecheck` stamp minus `stdlib-load` (typecheck against the cached stdlib env plus every
refinement pass); `cas-hash` is the cumulative stamp.

| program | compiler | front end median | to `cas-hash` median |
|---|---|---|---|
| hello world | base (bc118e651) | 6.40 s | 6.77 s |
| hello world | A | 6.68 s | 7.02 s |
| hello world | A+B | 4.08 s | 4.37 s |
| `bench/tree_transform.march` | base | 5.54 s | 5.77 s |
| `bench/tree_transform.march` | A | 5.59 s | 5.82 s |
| `bench/tree_transform.march` | A+B | 3.40 s | 3.61 s |

## Tests

`test_refinecheck`, group `stdlib-body-skip` (harness: `list.march` as a sibling module,
prelude unwrapped, as `bin/main.ml` prepends them): the skip engages and the user's
diagnostics do not move, and no diagnostic appears that the full walk does not produce;
prelude (sharing the user's list) is walked; `?audit` turns the skip off.
