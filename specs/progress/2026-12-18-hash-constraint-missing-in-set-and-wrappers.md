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

## Notes (2026-12-20, not fixed)

A temporary probe in `discharge_constraints` (print every `CInterface("Hash", TVar _)` it
skips) run over a program using HashMap listed the unconstrained generic hashers it reached:
`Set.key_hash` (and so Set's singleton, contains, insert, remove, union, intersection,
difference, is_subset, from_list, eq), `LinearMap` put/take/take_slot/fill/member,
`Crdt.equal` (crdt.march, `T(x)`), `Map.from_list_string`/`from_list_int` (concrete, fine),
and local `go` helpers inside already-constrained Map/HashMap/Enum fns. Running the probe
over every stdlib file one at a time (`march --check stdlib/X.march`, fresh HOME: `--check`
results are cached) would give the full list. Several Set functions have unannotated
params (`contains(s, elem, cmp)`), so stating `when Hash(a)` needs annotations, which may
move the Set refinement proofs; check test_refinecheck's Set cases with CI's z3.

## Fixed (2026-12-20)

Option (a): the constraint is inferred onto the caller's scheme. When a function is
generalized, each pending `CInterface("Hash", v)` whose `v` is a variable the scheme
quantifies is added to the scheme (`lift_pending_constraints` in
lib/typecheck/typecheck_env.ml, interface list `inferred_scheme_ifaces`). It is called at
all four generalization points in lib/typecheck/typecheck.ml: `check_fn` (top-level fns and
impl methods), a local `fn` (`ELetFn` in `infer_block`), and block and module-level `let`
bindings (a let-bound lambda). The constraint keeps the body's own variable: `instantiate`
substitutes by id, and `generalize`'s fresh copies share the id. It also stays pending, where
`discharge_constraints` skips it while it is a variable. Each instantiation re-raises it on
the caller's type, so it climbs through any number of wrappers.

The stdlib functions the probe above listed (Set, LinearMap, Crdt.equal, the local `go`
helpers) get the constraint by the same inference, with no annotation: `Set.insert` and
`Set.from_list` of a `Point` with no `Hash` are now `--check` errors. No stdlib file was
edited, so the Set refinement proofs are untouched.

Scope: `Hash` only. Inferring every interface would also reject programs that run today
through a structural `Eq`/`Show`/`Ord` fallback, a language rule that needs its own decision.
Documented in specs/lang/interfaces.md ("`Hash(a)`: Hashing").

Tests: test/test_compiler.ml ("inferred Hash constraint ..." cases: two wrappers, a local
fn, a let-bound lambda, and a `derive Hash` type that passes), and error-corpus cases
test/errors/missing_impl_9 (the `Point` wrapper above) and missing_impl_10 (`Set.insert`).
