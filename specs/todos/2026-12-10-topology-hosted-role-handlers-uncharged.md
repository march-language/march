# A role bound to an actor in a topology file is not charged with its handlers

`role R needs ...` now bounds a topology role bound to a function
(`specs/progress/2026-11-05-topology-role-grant-unenforced.md`), but not one bound to an actor.
The roots are found, and each reaches nothing: the generated adapters only `send` to the actor,
and `rr_host` (the actor behind a hosted front) is `None`, because the host is the adapter's
parameter `topology_a`, whose spawn is in a separate `Topology.offer_actor_role` argument.

Reproduction, on `examples/lab_app`: `Order.Ledger` is granted `IO.Console`. Add
`let _ = File.write("/tmp/x", "y")` to `LedgerActor`'s `on Deliver` and `needs IO.FileWrite` to
`mod Work`. `march --check --topology .forge/topology.json src/lab_app.march` exits 0.

A fix: for a root whose owner is a topology adapter, take the host from the digest's
`actor = "M.A"` binding, or from the actor the adapter's `topology_spawn_<A>` spawns.

Not a hidden write: the module must still declare the capability and the pool's derived
capabilities include it.
