# `--check` lowers the stdlib lazily

`march --check` (and `--check-json`, the interpreter and `--jit`, which share the path) lowered
the whole program, all ~4,000 stdlib functions included, on every front-end-clean run:
`cap_strict` is the default, so the capability ceiling always runs, and it reads TIR from
`Contract_pipeline.shared_check`, which called `Lower.lower_module` without `~lazy_bodies`. The
pre-mono prune then dropped nearly all of it before the pre-opt snapshot the ceiling reads.
`--compile` has lowered lazily since `2026-11-26-lazy-stdlib-lowering.md`.

## Change

- `bin/main.ml`: the lazy-lowering decision moved out of the compile path into one `lazy`
  value read by both lowerings, unchanged. `shared_check` gets it.
- `lib/tir/contract_pipeline.ml`: `shared_check ?lazy_bodies ?stamp_tir`.
- `--timings` under `--check` now shows `check-lower` (counts) and `check-pre-opt` (counts and a
  12-hex digest of the printed pre-opt TIR). The check path's lowering and pipeline, a third of a
  plain `--check`, were invisible after the `typecheck` stamp.
- `scripts/lazy-lower-gate.sh --check`: the identity gate for `--check`. See its header.

## Why the snapshot cannot change

- Both lowerings run `Contract_pipeline.run`, whose pre-mono prune has the gate the decision
  requires (opt, native, no hot reload, `dce-pre-mono` on). The check passes read the pre-opt
  snapshot, taken after the prune has dropped every unreached stub. The prune refuses loudly if
  it ever reaches one (`Dce_pre_mono.prune`'s tripwire); under `--check` that would surface as
  a `cap_unchecked` warning, which the golden corpora would show.
- The lazy demand loop roots on the prune's roots plus `Auth_rt.minted_callees`. The check
  pipeline's prune gets no extra roots, so the loop lowers a superset of what the prune keeps.
- The one reader before the prune, `Cap_static.host_scope_findings`, runs only with host-scoped
  network capabilities, which keep lowering eager. TRMC runs before the prune on stubs too, as
  in the compile path (covered by the `.ll` gate).
- A module with no entry point (a library file) has no prune roots; the demand loop then lowers
  every body (`Lower.lower_module`'s `Dce.root_names ... = []` branch), as eager lowering would.
- A program with an allocation obligation does not share (`shared_check` returns `None`) and
  stays eager, as do test mode and JS.

## Evidence

- `scripts/lazy-lower-gate.sh --check` over the IR corpus, `test/cap_conformance`, the multi-file
  fixtures, `specs/lang/types/{accept,reject}` and `test/errors`: all
  1,680 programs identical, lazy lowering engaged on 807 (5,883 s on 4 cores). Where it engaged
  fits the design: 441 of 463 `test/native`, 0 of 293 type rejects and 34 of 515 `test/errors`
  cases (a front-end error stops the TIR-side checks), 1 of the 38 `types/accept` files with no
  `fn main` (no prune roots: every body is lowered, and the output still matched): exit codes,
  diagnostics, `--check-json` and the pre-opt digest identical. Its `--self-test` (list fusion
  off on the eager side) reports RED. Two perturbations first tried for the self-test stayed
  green and were dropped: the pre-mono prune off (`dce-early` drops the same functions before
  the snapshot) and `simplify-pre` off (no effect on that program); the digest was added because
  the counts alone missed the fusion change.
- `ffi_codec.march`: `check-lower` 0.20 s lazy vs 0.44 s eager, pre-opt snapshot identical.
  Over 18 `test/native` fixtures (fresh HOME each, best of two): 0.24 s saved per check on
  average, about 13% of a warm 1.5-2 s check.
- Suites: errors (516), captures (192), cap_conformance (475) and run_compiler's capability and
  contract groups (322 tests in 20 groups, `--check` and its CAS-key group included) pass.

Found while doing this: the `--check` source cache does not key on `--disable-pass`
(`specs/todos/2026-12-05-check-source-cache-ignores-disable-pass.md`).
