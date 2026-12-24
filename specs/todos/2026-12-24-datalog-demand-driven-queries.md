# Datalog: derive only what a query needs

The engine is bottom-up only, so it derives every fact of every relation.
`Depgraph.why ~root ~target` computes `reaches` for all pairs when it needs
only the facts on a path from one root. Measured: closure with `All`
provenance on a random 300-node, 900-edge graph takes about 1 s.

Wanted: a magic-sets (demand) rewrite of the program for a query with bound
arguments, done on the rule AST before `compile`, so the evaluator does not
change.
