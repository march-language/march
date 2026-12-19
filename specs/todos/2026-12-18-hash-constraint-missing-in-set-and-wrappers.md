# `[P3]` `Set` and generic wrappers hash keys without a `when Hash` constraint (2026-12-18)

Follow-up to specs/progress/2026-12-17-hash-missing-for-containers.md, which added
`when Hash(k)` to the hashing functions of `Map`, `HashMap` and `Enum`, so a key type with no
`Hash` is a `--check` error there.

Still unconstrained:

- `Set` (stdlib/set.march) and the other stdlib modules whose functions call `hash` or the
  constrained `Map`/`HashMap` functions on a generic key (grep `hash(` and `HashMap.` in
  stdlib/: hamt, cluster_node, global_registry, pubsub, topology, dataframe, …).
- Any generic wrapper that does not itself state the constraint:

```march
mod Main do
  type Point = Point(Int, Int)
  fn add(m, k) do HashMap.put(m, k, 1) end
  fn main() do
    let _ = add(HashMap.new(), Point(1, 2))
    ()
  end
end
```

`--check` accepts this. `HashMap.put`'s constraint is instantiated on `add`'s unbound key
variable, which `discharge_constraints` skips, and it is not carried into `add`'s scheme. The
program runs interpreted (OCaml `Hashtbl.hash` fallback) but fails at `--compile` (no `Hash`
implementation for `Point`). Done when either the constraint is inferred onto an
unannotated generic caller's scheme, or the remaining stdlib hashing functions state it and the
gap for user wrappers is documented.
