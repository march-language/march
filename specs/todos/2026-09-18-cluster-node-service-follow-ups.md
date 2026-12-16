# `[P3]` Cluster node service: follow-ups

Filed 2026-09-18 when [[2026-09-18-cluster-node-service]] shipped (all four
phases). None of these blocks choreography access points.

## Open questions carried over from the design

- **Creation from wall-clock time** is monotone on one host but not across a
  clock step backwards; a persisted counter (`~/.march/node/<name>/creation`)
  is the alternative. The harness passes explicit creations.
- **Registering a local name instead of a pid** (`register_name(global,
  local_name)`, resolved through `Actor.whereis` on the holder), so a
  supervisor restart keeps the global binding valid.
- **ECONNREFUSED as Dead on multi-host deployments**, where a firewall can
  refuse too: maybe only when the advertised host is local. Needs a
  two-container measurement ([[2026-09-14-two-node-scenarios-partition-skew-monitor]]'s
  Docker-network variant).
- **The ticker** (a task sending `Tick` every 100 ms) versus a runtime timer.

## Things found while building it

- **`swim_driver.march` (and `json_stream.march`) do not check clean as the entry.**
  `march --check stdlib/swim_driver.march` reports `overlapping_impl`: `impl Eq(Event)`
  "conflicts with a generated implementation". It is a false positive of the typechecker,
  not a stdlib error (found 2026-12-16; the other modules of this item are fixed and pinned,
  see `specs/progress/2026-12-16-stdlib-modules-check-clean.md`). Both modules declare
  `type Event` with `derive Eq`. Types with one short name in two modules may each have an
  impl, and `register_impl_shape` (`lib/typecheck/typecheck.ml`) allows it when it knows both
  declaring modules. For a top-level impl of the ENTRY module it does not: pass 1 registers
  the entry's types under their bare names, the qualified `SwimDriver.Event` binding is made
  later (pass 1b), so `head_type_module` is `None` and the pair is treated as overlapping
  (a debug print showed `old=JsonStream new=NONE`). A user program with its own
  `type Event` + `derive Eq` that also uses `JsonStream` is accepted and runs correctly in
  both backends, so only stdlib modules checked as the entry see it. Fix: give
  `head_type_module` the entry module's own top-level type names at that one call site, then
  pin both modules clean in `test/dune`. Run `scripts/oracle-base.sh types` on it.
  Also seen only when the file is checked from outside the staged stdlib (so it is not
  treated as a stdlib module): `NetKernel` uses `IO.Mut` and `IO.Random`, and `SwimDriver`
  uses `IO.Mut`, without declaring them (`cap_ceiling`). The stdlib-mode check does not
  report these.
- **Three ClusterNodes in ONE process formed their mesh slowly** (more than 10 s
  in an in-process probe; three processes converge in about a second in
  `cluster_join`). Unexplained; nothing ships that way.
- **The partition witness does not isolate the Dead-member redial**: node-b's
  seed is node-a and seeds are redialled while unlinked, so the heal comes
  from there (a core test pins the Dead redial instead). A three-node
  partition where the healed pair are not each other's seeds would.
- **A typed send over the service.** `Node.send(peer, ...)` writes the socket
  directly and cannot be used on a node's connections; `Node.enqueue(q, ...)`
  with `ClusterNode.queue_for` works. A `ClusterNode.send(node, to, msg)` that
  the compiler rewrites like `Node.send` would read better.
- ~~Cluster session frames used `DropNew`~~: resolved by #518 (choreography frames are never
  dropped, `NodeQueue.Unbounded`), which applies to cluster mode too: its frames go through
  the same `SessionNode.send_frame`.
- **Cluster sessions with two roles on one node** (a node has no connection
  to itself; they would need a local route).
- `SwimDriver.dispatch` / `dispatch_all` still write a peer's fd directly;
  the service uses `action_frames`. Only the legacy fixtures use dispatch.
