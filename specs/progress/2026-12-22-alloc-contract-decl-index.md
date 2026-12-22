# `Alloc_contract` looks declarations up in an index, not a list (2026-12-22)

Package C3c of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md` (the TIR pass audit's
candidate 6, `specs/plans/audits/2026-12-21-tir-pass-audit.md`).

## What was slow

`Alloc_contract.decl_of` found a function's `@[no_alloc]` declaration with `List.find_opt` over the
program-wide declaration list. `check` called it for every emitted function, twice (once for the
hard and warn forms, once for the transient form), plus once more for each NoAlloc-policy function.
The two fixpoints, `allocating_fns` and `retaining_fns`, called it through `is_assume` for every
function on every round. On forgepm that is about 6,000 lookups over 12,000 entries.

## The change

`index_decls` builds a `Hashtbl` keyed by `d_name` once per entry point (`check`,
`allocating_fns`, `retaining_fns`). `decl_of` and `is_assume` take that index. Lookups still strip
the specialization suffix first, so a clone such as `f$Int` finds `f`.

Two declarations can share a base name. `List.find_opt` returned the first, so the index keeps the
first: it adds a key only when it is not there yet. The unit test
`alloc_contract` / "duplicate base name: first decl wins" (`test/test_alloc_contract.ml`) pins the
rule at the lookup, in `check`'s verdict and in the fixpoint's `assume` exemption. With the index
switched to last-wins (`Hashtbl.replace`) the test fails (`lookup: first decl`).

The pass produces diagnostics only, so the emitted IR cannot move.

## Evidence

- IR oracle, `scripts/oracle-base.sh ir` against merge-base `bd26436f11`: **IDENTICAL across 644
  programs.** Before trusting that, a deliberate fault in `check` (every function treated as
  allocating) made it go red: `bench_steady_state_ring` (a `cap no_alloc` module) stopped compiling,
  and the oracle reported `CHANGED`, exit 1.
- Timing, `examples/topology_app` (forgepm's registry dependencies cannot be fetched from the
  session that did this work: `forgepm.org` is not reachable, so this is the largest in-repo program,
  the same one `scripts/compile-time-bench.sh` uses). `--emit-llvm --opt 2 --timings --topology`,
  a fresh leaf edit per run, 5 runs each after a warm-up, the `alloc-contract` stamp minus the `opt`
  stamp:

  | | `alloc-contract` median | TIR window (`typecheck` → `alloc-contract`) | share |
  |---|---|---|---|
  | before | 87 ms | 3,574 ms | 2.43% |
  | after | 6 ms | 3,489 ms | 0.17% |

  The stage's time also contains one `Tir_metrics` walk for the stamp (`--timings` only), so most of
  the 6 ms left is that walk. A full `--compile --opt 2` of topology_app took 64 s, 52 s of it clang,
  so the 81 ms saved is about 0.13% of that build and about 0.7% of the 11.5 s before clang.
