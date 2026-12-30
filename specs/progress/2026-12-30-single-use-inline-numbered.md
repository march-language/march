# Single-use inlining numbers the functions

`lib/tir/single_use_inline.ml` runs in each of the optimiser's rounds, up to five. Each time it rebuilt a graph of
the whole program out of string sets, to learn which candidates are recursive. On forgepm the last round
did that for 5 candidates among 5,727 functions. It also worked out what a mentioned name refers to up to
three times: for the count, for the graph and to find the calls of a candidate.

Now functions are numbered, a name is resolved once per round, and the graph is an array of integers.
`Inline.recursive_nodes` is still the only cycle search in the optimiser: `recursive_names_in_graph`, which
the general inliner uses, calls it.

## Measured

forgepm at `0ace563`, a one-string edit, 4-core Linux cloud machine:

| | before | after |
|---|---|---|
| recursion check, all rounds | about 150 ms | 6 ms |
| the pass, all rounds, on saved TIR | about 480 ms | about 300 ms |
| `opt` stage of `--timings`, 6 builds each, in turn | 1.83 s [1.78–2.19] | 1.70 s [1.57–1.83] |

The saving is too small to see in the time of a whole build. What is left in the pass is reading bodies
(105 ms), counting (90) and the rewriting itself (55).

Tried and dropped: one mutable scope table instead of a set of bound names in `mentions`. It made no
measurable difference.

## Checked

- `scripts/oracle-base.sh ir`, dev and `--opt 2`: identical. forgepm: identical LLVM IR.
- `test/test_codegen.ml`, "recursion check against reachability": the cycle search agrees with a brute-force
  search on every graph of up to 3 nodes and on 500 random ones.

Part of step R4a of `specs/plans/2026-12-29-resident-compiler-plan.md`.
