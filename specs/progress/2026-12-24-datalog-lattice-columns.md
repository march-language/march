# Datalog: lattice columns and aggregation

Relations are plain sets of tuples of symbols and integers. There is no
`min`, `max`, `count` or `sum`, so "shortest dependency path" or "highest
version required" cannot be written as rules.

Wanted: a column that merges by a declared lattice join (Flix style), with
the monotonicity rule checked in `compile`. This changes what a fact is (a
key plus a merged value), so it should land before the row representation
gains more clients.

## Done

`lattice p min.` / `lattice p max.` declares that `p`'s last column merges:
one row per key, holding the smallest or largest value derived. Integer
arithmetic came with it, as a body literal `V := expr` (`+`, `-`, `*`).

- **Soundness.** A rule may read a lattice value that is still changing only
  if the value flows to a head of the same lattice kind through `+`, `-` a
  fixed amount, or `*` by a non-negative literal. Any other use (a comparison,
  a join, a key, a negation of the value) counts as a strict dependency, like
  `not`, so it is either placed in a later stratum or rejected as
  `Unstratified`.
- **Termination.** Arithmetic can count forever. `run` takes `max_rounds`
  (default one million per stratum) and returns `Diverged`. The guarantee "a
  compiled program always terminates" now holds for programs without `:=`.
- **No aggregation over a group** (`count`, `sum`) yet: only joins.

Tested against Bellman-Ford on random weighted graphs.
