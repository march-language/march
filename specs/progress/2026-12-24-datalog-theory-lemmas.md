# Datalog: the engine's laws as lemmas about a model

`lib/datalog/theory.march` (`mod DatalogTheory`) follows `Actor.Theory`: the
engine is OCaml, so the lemmas are about a March model of its stores, proved
by z3, and the engine is tied to the model by property tests. A guarantee is
`proved (model) · tested (engine)` and never more.

23 lemmas in four groups:

- **L1** a lattice merge is a join: commutative, associative, idempotent, for
  `min` and `max`, and for a stream of offers per key.
- **L2** a lattice value only moves one way, and `+ c`, `- c` and doubling
  commute with the join while negation does not. This is the reason for the
  monotone-use rule in `stratify`.
- **L3** a relation that is "old rows, then new rows" holds exactly both, so a
  join over grown relations is the old join plus the matches that use a new
  row on at least one side: semi-naive evaluation, and why `add` may continue
  a fixpoint.
- **L4** merging a stream of offers does not depend on where it is cut into
  rounds.

`forge/test/test_datalog.ml` runs `march --check` on the file and fails on any
lemma that is not proved, and on a missing z3 (no silent skip). Its `laws`
group tests the same statements on the engine.

Not modelled: stratified negation, delete-and-re-derive, and the demand
rewrite. Those are tested only.
