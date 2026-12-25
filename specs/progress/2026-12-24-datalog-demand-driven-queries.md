# Datalog: derive only what a query needs

The engine is bottom-up only, so it derives every fact of every relation.
`Depgraph.why ~root ~target` computes `reaches` for all pairs when it needs
only the facts on a path from one root. Measured: closure with `All`
provenance on a random 300-node, 900-edge graph takes about 1 s.

Wanted: a magic-sets (demand) rewrite of the program for a query with bound
arguments, done on the rule AST before `compile`, so the evaluator does not
change.

## Done

`Datalog.demand src query` is the magic-sets rewrite on the rule AST. Each
relation the query reaches gets a copy per binding pattern (`p@bf`) and a
demand relation (`m@p@bf`); bindings pass left to right through the positive
atoms as written. `Datalog.base_pred` maps a rewritten name back.

A relation that is negated somewhere, or is a lattice, or feeds one of those,
is not rewritten: it is evaluated in full. A query on such a relation is
returned unchanged.

`Depgraph.why` and `Depgraph.reachable` use it. On a 120-node chain, a query
for what node 117 reaches derives 6 facts in place of 7,260. A property test
holds the rewritten program's answers equal to the original's over five
programs (three closure shapes, one with negation, one with given facts on a
rewritten relation) and every binding pattern.
