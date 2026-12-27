# A3: a project's dependencies are typechecked once

Date: 2026-12-26. Plan: `specs/plans/2026-12-21-compiler-speed-parallel-plan.md` §5, package A3.
Design and reference: `specs/features/typecheck-layer.md`.

## What changed

`check_module_core` takes `?layer` (`lib/typecheck/typecheck.ml`). With it, a program that has
dependency modules (a `MARCH_LIB_PATH` directory outside the project's own directory) is checked
in two parts: the dependency modules first, then the project's. The state the first part ends in
is stored under `~/.march/cas/tclayers-v1/` and installed by later builds instead of being
computed. `bin/stage_typecheck.ml` has the key's driver half, the builder process, the
`MARCH_TYPECHECK_LAYERS` switch (`0`, `eager`, `verify`) and the verify mode;
`lib/cas/tc_layer_store.ml` is the store. `compile` and `march check` (`bin/main.ml`) pass the
hooks; the LSP, the REPL, the JIT, `march test` and `forge search` do not.

The plan's A3 was six PRs behind an opt-in switch. This is one change, on by default, with a
narrower scope: one layer for all dependencies together (not one per package), no reuse of the
dependencies' proofs (A3p), and the stdlib cache is left where it is.

## Measurement first: the per-origin split

forgepm at `0ace563` (107 project modules, 154 dependency modules in nine packages), this
compiler at `b8d14ad2`, 4-core cloud machine, each command run alone. CPU milliseconds inside
`check_module_core` from `MARCH_TC_PROF=1` (`lib/typecheck/tc_prof.ml`, added here), median of
three warm runs.

| | compile (`--compile`, hot reload) | `march check` |
|---|---|---|
| `infer` stage (compile) / whole typecheck (check) | 5.4 s | 4.7 s |
| pass 2, all modules | 3.95 s | 3.99 s |
| pass 2, project modules | 1.72 s | 1.89 s |
| pass 2, dependency modules | 2.00 s | 1.88 s |
| ... bastion | 0.83 s | 0.82 s |
| ... depot | 0.40 s | 0.38 s |
| ... conduit | 0.40 s | 0.36 s |
| ... march_doc | 0.14 s | 0.14 s |
| ... beacon, silo and the three beacon adapters | 0.19 s | 0.18 s |
| whole-program capability rows and grants (after pass 2) | 0.72 s | 0.53 s |
| stdlib environment load (outside `check_module_core`) | about 0.4 s | about 0.4 s |
| `stdlib-load` stage (parse cache) | 0.11 s | not stamped |
| `resolve-imports` stage | 0.38 s | not stamped |

Ceiling for a perfect dependency cache: the dependency modules' pass 2, 1.9 to 2.0 s in each of
the two processes, plus the stdlib environment load a hit no longer needs (0.4 s). It cannot
touch the project's own pass 2, the whole-program capability step, `resolve-imports` or the
stdlib parse. That is above the 1 s bar the task set, so the layer was built.

## What the layer costs and saves

Same setup, `march check`, CPU milliseconds per section, a hit:

| section | whole-program | with the layer |
|---|---|---|
| module order | (inside pass 2) | 56 |
| eligibility, key | 0 | 53 |
| read and install the layer (24 MB) | 0 | 216 |
| pass 1 | 29 | 4 |
| pass 2 | 3,990 | 2,230 |
| the rest | 690 | 690 |
| **sum** | **4,710** | **3,400** |

The project's own modules take about 0.25 s longer to check after an install than in a
whole-program check (2.2 s against 1.9 s). Not investigated; a freshly unmarshalled heap is the
likely cause. Net of that, and with the stdlib environment no longer loaded, a hit saves about
1.7 s of CPU in each process.

## Findings that shaped the design

1. **Dependencies are not a prefix of today's check.** On `main`, forgepm's dependency and
   project modules are interleaved both in the declaration list and in the order they are
   checked. A layer therefore needs a different order (dependencies first), not a cut of the
   existing one.
2. **Dependencies-first gives the same result on forgepm.** Diagnostics identical for both
   commands. LLVM IR byte-identical except the hot-reload manifest's hash line: 983 of 6,260
   per-function content hashes differ, because lowering names unsolved type variables by their
   number (`specs/todos/2026-12-26-tir-hash-sees-type-variable-numbers.md`).
3. **Each side must keep the whole program's relative order.** A first version let the
   dependency modules be ordered on their own. `MARCH_TYPECHECK_LAYERS=verify` found 16 extra
   bindings in forgepm's `march check` (`Conduit.Auth.*`, `Conduit.RateLimit.*`): a phantom
   re-export that depends on which of two modules is checked first
   (`specs/todos/2026-12-26-phantom-sibling-reexport-is-order-dependent.md`). With the relative
   order kept, verify reports identical: 406,481 lines for the check, 404,502 for the compile.
4. **Cold and warm cannot differ if there is no cold path.** The builder is a forked child; the
   parent always reads the layer from the store.
5. **A snapshot taken after a whole-program pass 1 would be useless.** It would hold the
   project's pass-1 bindings, spans included, so any edit that moves a line would miss. Pass 1
   is staged instead: dependencies, check them, then the project.

## What remains order-dependent after A9 (the E2 question)

A layer is valid if checking the project after installing it gives what checking everything in
order gives. What was checked, and what guards it:

| E2 §7 condition | Here |
|---|---|
| exported scheme with a free variable | A9's `close_dep_group` closes each group's schemes; the layer keeps the cell sharing between environment and type map, so a later link behaves as in a whole-program check |
| placeholder pinned from outside its group | cannot happen for a dependency: nothing outside the layer is checked before it |
| a group spans two packages | refused when a group has a dependency and a non-dependency module (`layer_ineligible`); groups inside the dependency set are closed as a whole-program check closes them |
| a reference to a module outside the package and its dependencies | refused when a dependency module refers to a project module or the entry module |

Not covered by a guard, covered by `=verify` and the key: a bare type, constructor or record name
declared by both a dependency and the project. The nominal identities that decide such a name
are computed over the whole program before the split and are in the key.

## Tests

`test/test_typecheck_layer.ml`, group `typecheck-layer` of the `compiler` suite: 17 cases, about
50 compiler runs on a program with two dependency roots, run four at a time.

- Off, cold (builds the layer) and warm (finds it) print the same and exit the same for
  `--check`, an interpreted run and `march check`; emit the same LLVM IR; print the same
  `--emit-core-ast`. The dependency's own warning is shown from a layer with its path and line.
- A stale layer is never used: an edited dependency source, another order of the dependency
  roots, a typing flag (`--no-cap-strict`), any `MARCH_*` variable, and a compiler with other
  bytes each miss.
- **Red proof.** With the dependency sources taken out of the key
  (`MARCH_TYPECHECK_LAYERS_TEST_WEAK_KEY=decls`), the same dependency edit is not noticed: the
  stale layer is hit and a program that no longer typechecks is accepted. `=verify` on that
  build exits 3.
- A project edit that moves lines hits. A comment-only dependency edit hits. A dependency that
  names a project module, or forms a cycle with one, turns the layer off with the same output
  as layers off. No dependency root: no layer.
- By default the second build makes the layer; a dependency edited before every build never
  gets one.
- Three builders at once: all succeed, one layer, no temporary file left.
- Every module-level `ref` and `Hashtbl` of `lib/typecheck/*.ml` is classified as layer state,
  key input, or neither with a reason; a new one fails the test until it is.

## Results

Alternating runs of `forge build` on forgepm (commit `0ace563`, 230 project modules, nine
dependencies), the compiler of the merge base against this one, same machine (4 cores), private
`HOME` each, one source edit before every build, 6 timed rounds a side after priming builds that
leave the layer in the store. Median (range), seconds:

| | base | with the layer |
|---|---|---|
| body edit: `infer` stage of the compile | 5.36 (4.81-5.80) | 3.20 (3.04-3.78) |
| body edit: `march check` | 20.95 (20.18-21.22) | 17.94 (16.84-19.81) |
| body edit: whole `forge build` | 33.14 (30.90-35.05) | 31.33 (29.23-37.12) |
| type edit: `infer` stage of the compile | 5.40 (5.16-6.20) | 3.25 (3.18-3.37) |
| type edit: `march check` | 21.82 (19.95-22.94) | 18.17 (17.78-18.85) |
| type edit: whole `forge build` | 35.22 (33.44-37.83) | 33.10 (31.00-35.56) |

The `infer` ranges do not overlap. The whole-build ranges do: the build is about 2 s shorter in
the median, inside a spread of several seconds.

`MARCH_TYPECHECK_LAYERS=verify` on forgepm: the layered and the whole-program typecheck agree on
every diagnostic, type-map entry, scheme and capability closure, for `march check` (406,481
lines compared) and for the compile (404,502). The oracle results are in the pull request.

## Left open

- `specs/todos/2026-12-26-typecheck-layer-holds-the-stdlib-again.md`: the layer repeats the
  stdlib's environment (24 MB for forgepm).
- `specs/todos/2026-12-26-typecheck-layer-misses-on-project-type-names.md`: a new project type
  misses the layer.
- `specs/todos/2026-12-26-tir-hash-sees-type-variable-numbers.md` and
  `specs/todos/2026-12-26-phantom-sibling-reexport-is-order-dependent.md`: older than this work,
  found by it.
- One layer per dependency package, proof reuse for dependencies (A3p), and moving the stdlib
  cache under `~/.march/cas/` (the plan's PR 3) are not done.
- `scripts/determinism-oracle.sh` was not extended to layered builds; the layer tests cover
  cold against warm on one program.
