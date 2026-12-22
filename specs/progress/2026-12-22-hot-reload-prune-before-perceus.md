# Hot reload: prune before Perceus (C3a)

Package C3a of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md` §4.1, from candidate 1
of the C1 audit (`specs/plans/audits/2026-12-21-tir-pass-audit.md`).

## What was wrong

`Contract_pipeline.run` turned off the early DCE (the `Dce.prune_unreachable` right after Defun)
under `--hot-reload`. Every hot-reload build, which is every `forge build` of an app that deploys
hot (forgepm included), carried the whole prepended stdlib through Borrow, Perceus, Drop, Escape
and the first optimiser round, and only the optimiser's DCE dropped it. On forgepm Drop built
4,850 drop functions for it and the first optimiser DCE then removed 13,246 of 19,752 functions.

## The change

`lib/tir/contract_pipeline.ml`: the early DCE runs under hot reload too, with every hot-reload
slot (`Hot_reload.is_slot_fn`) added to its pins, next to the roots it already had (entry points,
exports, tests, the extra roots, the `remote_ref_hashes` targets, NoAlloc functions).
`Hof_spec` and owned-call clones stay off under hot reload. The pre-mono prune stays off under
hot reload (not needed for this saving; a later step if wanted). `--disable-pass dce-early`
turns the new prune off along with the old one.

Why the slots are roots: the driver hashes the PRE-OPT TIR for the hot-reload tables
(`hr_slot_hashes ~pre_opt`, the pass-2 fallback hashes, `.hcr_manifest`, the `callers:` scan),
and a deploy compares a node with its `--compile-so` patch function by function. Rooting the
slots keeps every slot, and what it reaches, in `pre_opt` exactly as before, whether or not the
entry reaches it. The kept set is decided by roots that a node build and a patch build of the
same source share, so it cannot differ between the two.

What drops out of `pre_opt` is code neither an entry point nor a slot reaches. The final DCE
removed it anyway; the visible effect is that the `.hcr_manifest` (and the RPC/hot-reload hash
tables built from `pre_opt`) no longer list those functions. Non-hot-reload builds already
pruned at this point, so every consumer of `pre_opt` already ran on a pruned module there.

## Guard

`test/test_hcr_hash_stability.ml`, "hot-reload prune keeps slot-only code in node and patch"
(suite `compiler`, `Slow`): a slot nothing calls (`only_slot`), its lifted lambda and the
`List.sort_by` specialisation only it reaches must have manifest lines in both the node build
and the `--compile-so` patch; the two manifests must list the same functions; and an unreached
stdlib module (`Csv.`) must have none. Proven red both ways: with the slot pins removed it fails
"the node manifest has no line for only_slot"; with `MARCH_DISABLE_PASS=dce-early` it fails
"unreached stdlib code is pruned".

## Measurements

forgepm could not be built here: its registry dependencies (`beacon-bastion`, `beacon-depot`,
`beacon-silo`) are only on forgepm.org, which this network blocks. Measured instead on
`examples/topology_app` (the C1 audit's second corpus), staged as the audit stages it, compiled
`--compile --opt 0 --hot-reload TopologyApp --topology .forge/topology.json`, CAS artifacts
cleared before each run, before (`main` e754848c) and after alternating, 4 runs each, medians
in seconds:

| window | before | after | change |
|---|---|---|---|
| defun → perceus (prune + Borrow + Perceus) | 1.47 | 0.61 | −0.86 |
| drop | 0.78 | 0.30 | −0.48 |
| escape | 0.18 | 0.05 | −0.12 |
| opt | 2.85 | 2.31 | −0.55 |
| TIR (lower → alloc-contract) | 6.74 | 4.74 | −2.00 (−30%) |
| llvm-emit | 3.89 | 3.42 | −0.46 |
| total wall | 23.36 | 19.76 | −3.60 (−15%) |
| user CPU | 22.26 | 18.69 | −3.57 |

Function counts (`--timings`): before, Perceus ran on 8,264 functions and Drop grew them to
11,035; after, 2,987 and 4,333. After `opt` both are identical (fns=3119 allocs=5084 inc=3257
dec=11015 reuse=982 jp=541). llvm-emit is faster mostly because the manifest is shorter
(9,321 lines → 190 on the guard test's fixture).

On a small program the share is larger than the audit's forgepm estimate (about 8%) because the
stdlib is most of the TIR; forgepm has more code of its own.

## Release IR

The IR oracle compiles without `--hot-reload`, where this change does nothing:
`scripts/oracle-base.sh ir` against `e754848c` is IDENTICAL over 654 programs. Proven able to
go red: the same check with `MARCH_DISABLE_PASS=opt.fold` reports CHANGED (196 programs).

Under `--hot-reload` the IR moves as the plan expected, inside function bodies only: local SSA
name numbers (`_i28468` → `_i408`) and some inlining nesting (`$df19_i_i` → `$df2_i`), from
`Single_use_inline`'s counts no longer seeing callers in dead stdlib code. The set of defined
functions does not move: topology_app under `--hot-reload` defines the same 3,168 functions
before and after, in the node build and in the `--compile-so` patch. Its manifest goes from
9,726 lines to 3,663, the same in node and patch.

Benchmarks (`--opt 2`, not hot reload, so the `.ll` is byte-identical before and after;
the binaries differ only by link paths): `bench/list_ops.march` 0.05 s both;
`bench/tree_transform.march` median of 5 interleaved runs 2.87 s before, 3.01 s after,
within run-to-run spread (2.77–3.51 s after) on identical IR.
