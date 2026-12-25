# Datalog theory: no lemmas for negation, retraction or the demand rewrite

`forge/test/datalog/theory.march` proves laws about lattice merges and about growing
relations. Three parts of the engine have property tests but no model:

- stratified negation (a lower stratum is complete before it is negated);
- delete-and-re-derive (what is removed and put back equals a fresh run);
- the magic-sets rewrite (same answers as the original program).

Each needs a model of rules, not only of stores, so it is a larger piece of
work than the first 23 lemmas.

The engine (`stdlib/datalog.march`) proves the integer lattice laws about
its own `int_join`. Laws about whole relations cannot be stated about its code
yet: a relation is a `Map` keyed by `String`, and the checker reflects neither.
