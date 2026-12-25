# Datalog engine prototype, with forge's dependency graph as first client

**What landed.** `lib/datalog/` (`march_datalog`): a small Datalog engine in
pure OCaml with no dependencies.

- **Language.** Rules over symbols and integers, stratified negation,
  comparison filters (`=`, `!=`, `<`, `<=`, `>`, `>=`), `_` as an existential
  variable under `not`. A text syntax (`Datalog.parse`) and the same thing as
  an OCaml AST.
- **Static checks** (`Datalog.compile`). Arity agreement, safety (every head,
  negated or compared variable is bound by a positive atom) and
  stratification. A program that passes always terminates.
- **Evaluation.** Semi-naive, one stratum at a time. Relations keep rows in
  insertion order with a hash index per set of bound columns, built on first
  use. The join order is planned per rule: the delta atom first, then the
  atom with the most bound columns.
- **Provenance.** `Off`, `First` (one derivation per fact, enough for
  `explain`) or `All` (every rule instance). `explain` returns a finite proof
  tree: a fact's first derivation only uses facts that were added before it.
- **Determinism.** Hash tables are used for lookup only. Output is sorted.

**First client.** `forge/lib/depgraph.ml` states the dependency graph as
`depends/2` facts and three rules (`reaches`, `cyclic`). It gives `why` (the
same contract as `Deptree.why`), `reachable`, `cyclic` and `explain`. No forge
command calls it yet: `forge why` still uses `Deptree`.

**Tests.** `forge/test/test_datalog.ml`, run by `@forge/test/runtest`:
unit cases for each feature and each rejected program, and four properties on
random graphs. Three formulations of transitive closure (right-linear,
left-linear, non-linear) equal a breadth-first reference; the result does not
depend on rule or fact order; every derived fact has a finite proof; and
`Depgraph.why` equals `Deptree.why` as a set of paths. Removing the fixpoint
loop, or ignoring negation, turns the suite red.

**Speed, measured once on the dev container.** Closure of a 500-node chain
(125,250 facts): 0.19 s without provenance, 0.37 s with `First`. A random
graph of 1,000 nodes and 3,000 edges (872,348 facts): 4.1 s and 7.7 s.

**Not in the prototype.** See the open items filed the same day:
`datalog-incremental-add-retract`, `datalog-demand-driven-queries`,
`datalog-lattice-columns`, `datalog-forge-command`.
