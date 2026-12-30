# The TIR stages of a dev `forge build` (lane C, after hot reload left dev builds)

Date: 2026-12-28. Lane C of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`. It replaces the
absolute numbers of `2026-12-21-tir-pass-audit.md` (C1) for dev builds: C1 measured hot-reload builds.

## How it was measured

- Compiler: `main` at `73e1d3b6`. Program: forgepm at `0ace563`, `forge build`, warm caches, one edit
  per build. Machine: a 4-core Linux cloud container.
- **Before/after** (the first table): six alternating runs per side and edit, each side with its own
  toolchain, HOME and project copy. Medians, ranges in brackets.
- **Per pass**: a copy of the compiler with a timer after every pass, one run per edit. Module sizes
  are counted outside the timed windows. The extra timers and counts make a run about 10% slower, so
  read these as shares. `nodes` counts expression nodes.
- Body edit: a literal added to `reserved_names`. Type edit: the `Email` record gains a field.

## Before and after

| stage, seconds | body edit, before | body edit, after | type edit, before | type edit, after |
|---|---|---|---|---|
| **`forge build`** | 26.65 [24.84–33.79] | 21.80 [20.93–26.15] | 30.10 [28.33–32.48] | 25.66 [24.38–28.45] |
| compile | 25.94 [24.18–33.08] | 20.93 [20.07–25.13] | 29.20 [27.50–31.57] | 24.97 [23.66–27.77] |
| **TIR, `lower` to `hash-tables`** | 10.35 [10.10–13.82] | 6.70 [6.44–7.31] | 10.87 [10.35–13.92] | 7.32 [6.37–8.25] |
| `lower` | 2.35 [2.32–3.81] | 1.26 [1.22–1.64] | 2.54 [2.44–3.31] | 1.44 [1.23–2.07] |
| `dce-pre-mono` | 0.30 [0.29–0.30] | 0.13 [0.12–0.13] | 0.31 [0.29–0.46] | 0.13 [0.12–0.16] |
| `mono` | 0.20 [0.20–0.21] | 0.28 [0.27–0.28] | 0.23 [0.20–0.29] | 0.27 [0.26–0.34] |
| `perceus` | 1.73 [1.68–2.53] | 1.68 [1.64–1.71] | 1.75 [1.68–2.35] | 1.78 [1.61–2.14] |
| `drop` | 0.37 [0.36–0.66] | 0.22 [0.21–0.23] | 0.38 [0.37–0.39] | 0.23 [0.21–0.29] |
| `opt` | 4.40 [4.30–5.26] | 2.18 [2.08–2.73] | 4.55 [4.31–5.82] | 2.34 [2.10–2.67] |
| `cas-hash` | 0.41 [0.39–0.42] | 0.33 [0.32–0.42] | 0.42 [0.40–0.58] | 0.33 [0.32–0.48] |
| `llvm-emit` | 2.35 [2.21–2.87] | 2.61 [2.29–3.07] | 3.77 [3.45–4.05] | 3.80 [3.27–3.96] |
| `clang-units` | 2.12 [1.54–3.31] | 1.60 [1.56–2.01] | 3.39 [3.14–4.20] | 3.53 [3.25–3.91] |

A stamp holds everything since the one before it, so some names mislead: `lower` includes erasing proof
code and the dependency-grant passes, `dce-pre-mono` includes TRMC, `perceus` includes borrow inference
and `Hof_spec`, and `opt` includes capability attribution. `mono` is
0.08 s slower after the change and was not looked into; it does the same work as before.

Of the 4.9 s saved on a body edit, 3.65 s is the TIR stages. The rest is mostly `clang-units`, which
this change does not touch: noise between runs. An earlier set of five runs, before the TRMC and
IO-order changes, gave 24.8 s to 21.4 s (body) and 27.3 s to 23.7 s (type).

## Where the time went before (body edit; the type edit has the same shape)

| part | ms | functions, nodes after it |
|---|---|---|
| **`lower` stamp** | | |
| erase lemmas and ghost code | 650 | |
| lower every body | 840 | 9,581 fns, 201,685 nodes |
| uniquify binders | 90 | |
| `Auth_rt` (dependency grants) | 630 | 9,754, 213,326 |
| **`dce-pre-mono` stamp** | | |
| TRMC | 315 | 9,830, 215,592 |
| prune | 120 | **4,003, 91,645** |
| **mono, html-dps, fusion, defun** | 690 | 6,453, 108,386 |
| **`perceus` stamp** | | |
| early DCE, kind table, portable check | 190 | 6,218, 103,315 |
| `Hof_spec` | 130 | 6,888, 114,522 |
| borrow inference | 950 | |
| Perceus | 670 | 7,264, 200,830 |
| **drop, escape** | 670 | 9,257, 233,744 |
| **`opt` stamp** | | |
| capability attribution and ceiling | 330 | |
| `Opt.run` | 4,070 | 5,726, 234,067 |
| final prune | 100 | |

The five rounds of `Opt.run` before the change (functions a pass changed: inline / single-use / cprop /
fold / dce):

| round | ms before | ms after (this run also under `perf`) | functions in | changed |
|---|---|---|---|---|
| 1 | 1,277 | 848 | 9,257 | 3,421 / 823 / 3,660 / 91 / 2,879 |
| 2 | 745 | 486 | 6,274 | 800 / 188 / 886 / 45 / 820 |
| 3 | 727 | 261 | 5,778 | 92 / 16 / 138 / 21 / 133 |
| 4 | 645 | 153 | 5,730 | 1 / 0 / 4 / 3 / 4 |
| 5 | 677 | 122 | 5,726 | 0 / 0 / 1 / 1 / 1 |

By pass, all rounds, before: dce 1,332 ms, single-use-inline 1,307, inline 566, known-call 272, cprop
228, simplify 102, join-points 98, fold 95, fusion 72. `Join_points`, `Known_call` and `Fusion` changed
no function in any round.

## The two surprises

**1. `opt`, `lower` and `perceus` did not get cheaper when hot reload left dev builds.** Package C3a had
already closed the gap: since then the early DCE after Defun runs in both kinds of build. The same
source, function counts after a pass:

| after | dev build | hot-reload build |
|---|---|---|
| lowering | 9,581 | 9,581 |
| Defun | 6,453 | 16,097 |
| early DCE | 6,218 | 6,415 |
| drop | **9,257** | 8,326 |
| `Opt.run` | 5,726 | 6,257 |

Pruning before Mono saves Mono to Defun (that is the 0.6 s `mono` lost). From Perceus on, the programs
are the same size, and the dev one is then the larger: `Hof_spec` and Perceus's owned clones run only
there. `lower` was equal because lazy stdlib lowering was off in both: it was switched off whenever a
project grants a dependency a capability, and forgepm does.

**2. A body edit reuses 5 of 8 units in a dev build and 7 of 8 with hot reload.** The edited literal
really is in three units. `reserved_names` is small and pure, so a dev build inlines it into its
callers' callers, and they are apart: `Accounts.User.valid_username`, `Api.PackagesHandler.publish`,
`Orgs.Org.create_org`. Between two such builds the texts of the three units differ in that one string
constant. A hot-reload build never inlines a reloadable function, so only its own unit changes.
Placement cannot fix this; not inlining across modules in dev builds would, at a cost to the programs.

Looking for it turned up two things that this edit does not show:

- The first builds after a dependency or compiler change emitted all 8 units although 7 had the same
  text, because the pre-emit key listed the program's IO modules in the order they were type-checked.
  Fixed: `specs/progress/2026-12-28-emit-key-io-module-order.md`.
- The partition cuts at exact shares of the program's weight, so an edit that changes a function's size
  sometimes moves a cut: 2 of 6 such edits reused 2 or 3 units instead of 5. A partition that keeps its
  cuts was tried and dropped, because its less equal units cost the other edits as much:
  `specs/todos/2026-12-28-unit-cuts-move-with-weight.md`.

## What is left, largest first

| part | ms | |
|---|---|---|
| `Opt.run` round 1 | 850 | every function is new to it; `single-use-inline` and `dce` are half |
| borrow inference | 660–950 | `specs/progress/2026-12-29-borrow-inference-callees-first.md` |
| Perceus | 570–670 | not looked at |
| erase lemmas and ghost code | 390 | five walks of the whole program |
| lower the dependencies' unreached functions | about 100 (by share) | `specs/todos/2026-12-28-lazy-lowering-for-dependency-modules.md` |
| capability attribution and ceiling | 250 | not looked at |

Outside the TIR: `infer` and `refine` are 8.5 s of the 20 s that remain.
