`[P2]` A function that is generic in a type cannot be named as a value in a lemma (2027-01-01)

A lemma can pass a named function where a function is expected (`Map.raw_get(m, k, Map.str_cmp)`,
`Hamt.total_by(cs, node_total)`), and the checker reads it. It does not when the named function
has a type variable in its signature: the predicate is skipped (`reflect-fuel`, with no hint that
the name is the reason).

    ghost pfn node_total(node : MapNode(k, Int)) : Int do .. end
    @[lemma]
    pfn y1(none : List(MapNode(k, Int))) : {Unit | none != Nil || Hamt.total_by(none, node_total) == 0} do () end
    -- skip reflect-fuel; with node_total at MapNode(String, Int): proved

Cost so far:

- `Map.total`, `Map.values_nonneg` and their laws (`total_after_insert`, `fold_add_value`,
  `max_merge_total`) are stated for `Map(String, Int)`, not `Map(k, Int)`.
- `CRDT.ORSet.T(a)` cannot use `Map.merge_with`'s laws for its tag lists: the joining function
  `(a, List(String)) -> (a, List(String)) -> ..` is generic in `a`.

What is needed: instantiate the named function at the types of the call (the monomorphic
instance is what the lemma is about), or say in the skip which name was not read.
