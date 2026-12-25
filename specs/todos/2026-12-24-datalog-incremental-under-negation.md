# Datalog: incremental add and retract under negation and lattices

`Datalog.add` and `Datalog.retract` are incremental only for a program with no
negation and no lattice. Any other program is evaluated again from nothing on
every change.

Wanted: per-stratum maintenance. A change to a lower stratum is a set of
additions and removals for the stratum above, where an addition under `not`
acts as a removal. Lattice relations need the previous value kept, or a count
of supports, to undo an improvement.
