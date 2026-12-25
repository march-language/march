# `Hamt` bitmap, dense-list and branch laws; halving steps for bit operations

**Done 2026-12-25.**

## What changed

`stdlib/hamt.march` has 47 new verified lemmas (50 with the three root-argument laws). They
are the first step of proving `Map` and `Set` instead of assuming them.

**Slots and bitmaps** (17). `hash_slot_range`; `bitmap_has_set`, `bitmap_has_set_other`,
`bitmap_has_clear`, `bitmap_has_clear_other`; `bitmap_rank_range` (a rank is in `[0, slot]`),
`bitmap_rank_le_popcount`, `bitmap_rank_below_popcount` (the rank of an occupied slot is a
valid index), `bitmap_rank_monotone`, `bitmap_rank_strict` (two occupied slots never share an
index), `bitmap_rank_set_higher`, `bitmap_rank_set_lower`, `bitmap_popcount_set`; and four
halving laws the others use (`bitmap_has_halve`, `bitmap_set_halve`, `bitmap_clear_halve`,
`bitmap_rank_halve`). Each bitmap law is an induction on the slot number: halving the bitmap
moves every slot down by one.

**Dense list** (27). For `list_insert_at`, `list_replace_at` and `list_delete_at`: the length
law, the element at the index, and that every other element stays (or moves by one). The
loops carry a reversed accumulator, so each law is first proved for the loop with any
accumulator (`*_go_*`, with three laws about `rev_onto`) and then stated for the function.
Positions are read with `List.nth_opt`.

**One branch node** (3). For the arm of `hamt_insert` that puts a new leaf in an empty slot,
given a well-formed branch (`len(children) == int_popcount(bitmap)`):
`branch_insert_keeps_shape` (the result is well formed), `branch_insert_then_get` (the slot
is occupied and its rank indexes the new leaf) and `branch_insert_keeps_others` (every other
occupied slot still indexes the child it had).

## Implementation change

The loops of `list_insert_at`, `list_replace_at` and `list_delete_at` were closures inside
each function, and two of them captured `elem`, so the checker could not read them (R1).
They are now the top-level `insert_at_go`, `replace_at_go`, `delete_at_go` and one shared
`rev_onto`. Same algorithm, same order of allocation. Checked on a probe program (inserts,
removals, lookups, folds, a collision bucket): same output interpreted and with
`--compile --opt 2`, before and after. Compiled, 300k inserts + lookups + 100k removals took
6.1 s before and 5.8 s after (mean of six runs), and the emitted IR is about 1000 lines
shorter (no closure records for the loops). `bench/hash_map_bench.march` prints the same
checksums and its time is within noise.

## Checker change

`Refine_reflect.unfold`'s `bit_facts` add one halving step per ground application of a bit
operation, and `int_and(x, -1) == x` in both operand orders:

- `x & m == 2 * ((x div 2) & (m div 2)) + (1 when both are odd)`;
- `x >> n == (x div 2) >> (n - 1)` for `n` in 1..61;
- `1 << n == 2 * (1 << (n - 1))` for `n` in 1..61, and `1 << n >= 1` for `n` in 0..61;
- `popcount(x) == popcount(x div 2) + x mod 2` for `x >= 0`.

Each is an identity of 63-bit two's-complement integers. The halved application is a new
term that gets the existing bounds and no further step, so a query grows by one term per
application. `test/test_refine_int_ops.ml` checks the identities on OCaml's own operations
(23 values, the smallest and largest Int among them, all shift amounts), that the solver
proves each one as a lemma, and that eight neighbours do not prove (a step without the carry
bit, a shift step for any `n`, the popcount step for a negative value, `int_shl(2, n)`).

A first attempt gave the solver one case per bit position (62 implications per application).
It proved the laws without induction but took 7 million solver steps a query against the
50 thousand a reflection query may use, so it was dropped.

## Tests

- `reflect-int-ops`: three new cases for the halving steps.
- `reflect-stdlib-list`: eight mutation cases (`Hamt: ...`), each a one-line slip in
  `hamt.march` that must break the named lemma, and the 26 main lemma names in the
  manifest-admission case.
- `stdlib/lemmas.verified` regenerated; 20 lemmas in the law files that reach `Hamt` through
  `Map` changed hash because the list helpers moved.
- Audit baselines: `stdlib_hamt` user code 3 to 121, every user+stdlib count up by 118.
