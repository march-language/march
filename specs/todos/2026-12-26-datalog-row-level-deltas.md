# Datalog: row-level changes through negation and lattices

**Logged:** 2026-12-26. Follows
`specs/progress/2026-12-26-datalog-incremental-under-negation.md`.

`Datalog.add` and `retract` skip the groups of relations a change does not
reach, but a group that reads a removal, a negated addition or a moved
lattice value is emptied and evaluated whole. One new edge under
`cut(X, Y) :- node(X), node(Y), not path(X, Y)` costs all of `cut`.

Wanted: an added row of `path` removes the `cut` rows it blocks, and a removed
one brings them back. This needs delete-and-re-derive with a delta on negated
atoms, and for a lattice either the previous value or a count of supports.

Measure first whether a real program needs it: `forge check` and `forge facts`
only ever evaluate once.
