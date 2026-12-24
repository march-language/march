# Datalog: lattice columns and aggregation

Relations are plain sets of tuples of symbols and integers. There is no
`min`, `max`, `count` or `sum`, so "shortest dependency path" or "highest
version required" cannot be written as rules.

Wanted: a column that merges by a declared lattice join (Flix style), with
the monotonicity rule checked in `compile`. This changes what a fact is (a
key plus a merged value), so it should land before the row representation
gains more clients.
