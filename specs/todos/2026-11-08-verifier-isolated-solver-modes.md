`[P2]` Isolated solver modes: `assert P by bitvector`, `by nonlinear`, `by compute`.

Source: `specs/2026-11-08-auto-active-verifier-lessons.md` (research survey, 2026-11-08), recommendation 4.

## Why

Verus discharges `assert P by(bit_vector)`, `by(nonlinear_arith)`, `by(integer_ring)` and
`by(compute)` as separate queries that see no ambient facts unless they are passed in. Hard
theories then stay out of every other query, which keeps the default context linear and fast.
Step 11 needs it: proving `Set`/`Map`'s lookup and remove contracts needs bit-level facts
about `bitmap_set`/`bitmap_has`/`bitmap_rank`/`int_popcount`
(`2026-11-06-prove-map-set-contracts`, stage C). Today those can only be trusted laws.

## Wanted

- `assert P by bitvector(x, y) do … end`: P is checked in a bit-vector encoding of March's
  Int. That encoding must model the 63-bit normalisation of compiled Int,
  with only the named facts imported. On success P is available as an ordinary
  fact.
- `by nonlinear`: P checked with nonlinear arithmetic enabled, isolated.
- `by compute`: P is closed and decided by evaluation (reflection/PLE), with no SMT at all.
- Each mode's VC is cached like any other.

## HAMT bitmap bridge

The HAMT helpers in `Map` and `Set` operate on bitmap values from zero to
`2^32 - 1`. A slot is in `0..31`. The prefix-count identity additionally
uses endpoint 32 to count the entire bitmap. These operands and the
intermediate left shifts are exact on 63-bit native and interpreter Ints
and fit within JavaScript's safe integer range. March rejects shift counts
outside `0..62`. On the bridge's nonnegative operands, arithmetic right shift
agrees with unsigned right shift.

The SMT model represents the word operations with 63 bits and counts the
low 32 bits as an integer. The upper bits are zero throughout the rank and
insertion operations. Inserting at `i` increases the rank at `j` by one
exactly when `i < j` and slot `i` was clear. Clearing an occupied slot below
`j` decreases that rank by one. Counting at endpoint 32 counts the whole
bitmap. The link from that count to the dense child-list length belongs to
the HAMT representation invariant.

LLVM lowers these operations to signed `i64` values and masks off bit 63
before `ctpop`. The standalone solver check proves that sign-extending
these bounded Int63 inputs and operating at width 64 gives the same
membership, edit, and rank-prefix words as width 63. Every intermediate
left shift is at most `2^32`, so the native and interpreter operations take
their in-range paths and produce the same words without wraparound.

`python3 scripts/check-hamt-bitmap.py` checks the current helper definitions,
proves 40 obligations covering the width conversion, word equations and
all 32 popcount insertion and deletion cases, and
requires a counterexample for a wrong mask. The
[runtime fixture](../../test/refine/quantifiers/hamt_bitmap_bridge.march)
checks insertion, deletion and rank for each slot and replays that
counterexample on the interpreter and LLVM native backend. These checks
establish the bounded word model independently of March's refinement checker.

## Done when

The bitmap rank/set laws the HAMT proof needs are proved with `by bitvector`, not assumed. There
are negative controls (a wrong mask, off-by-one shift). An unsupported operation in a
bit-vector block is a clear error, not an `unknown`.
