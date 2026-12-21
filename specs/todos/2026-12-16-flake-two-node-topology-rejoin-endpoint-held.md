`[P3]` `two-node[topology_rejoin]`: node-b sometimes reports its endpoint held after restart (2026-12-16)

Seen on CI, `two-node (3/3)`, PR #1533 (run 49650858489, job 152983100364, head cfb8c7323):

```
two-node[topology_rejoin]: node-b output differs from node_b.expected:
@@ -5,4 +5,5 @@
 node-b: took Ledger.Server back after settling
 node-b: up, creation 1
 node-b: up, creation 2
+topology: Ledger.Server: cannot be offered on node-b: its endpoint name is held by another offer on this node (...)
 topology: Ledger.Server: node-b ranks for it but a peer counts it as rejoined and it is settling; leaving it to the nodes already counted
```

The scenario still finished (`took Ledger.Server back after settling`); only the extra report line
differs. `held_by` was empty, so `Topology.on_conflict` (`stdlib/topology.march`) found no other open
offer of this node holding the index: after the SIGKILL and restart (creation 2), node-b's offer
attempt hit an endpoint name that something still held. Likely a timing race between the restarted
node's first placement tick and the release of the old offer's endpoint.

Locally (4-core container), four copies at a time: 1 failure in 28 runs on #1533's branch, 0 in 16
on a main-based build. The PR (task cancel state) touches nothing in topology or sessions, and the
numbers do not separate the two builds.

Next step: capture node-b's full log on a failure (the evidence artifact has it), and check what
holds the endpoint name at creation 2: the old offer's registry entry, or an in-flight close.

## 2026-12-20: not reproduced; what the code rules out

Stress run on this branch (4-core container, load average 20-28 from other builds):
`scripts/two-node.sh topology_rejoin` with prebuilt nodes, 40 runs two at a time and 72
runs six at a time: 112 passes, 0 failures. The CI evidence artifact could not be
fetched from this environment (its storage host is blocked), so node-b's full log of the
failing run is still unread.

What reading the code settles:

- The report fires on the FIRST refused open of creation 2. `open_role` stays silent
  only within `conflict_grace_ms` (5 s) of this node's last `retire` (`rt` in
  `st.meta`), and creation 2 retires nothing before it first opens the role, so the
  transient-name exemption never covers a restarted node.
- The refusal is `ClusterNode.register` failing inside `SessionNode.open_offer`, which
  maps ANY `RegisterError` to `AlreadyOffered(my_role)` and drops `Taken(holder)`'s
  holder. That is why the report cannot say who held the name.
- It is not the creation-1 binding. `reserve` checks the mirror `h.names`, built from
  `st.vis`, and `visible` hides a binding of this node whose creation is not the current
  one (`e.node_id == st.me` -> `e.creation == st.cfg.creation`); `retire_stale`
  tombstones it on the first registry merge. node-a hides it too once it sees creation 2.
- `held_by` is empty because `on_conflict` lists this node's OTHER roles with the same
  index (`name != role_name`), and node-b places only one role. A holder that is an
  earlier offer or registration of THIS role on creation 2 would also show as empty.
- So the holder was a creation-2 binding or a pending claim (`h.claims`, released by the
  node actor only after it processes the `Register`) of the same name under another
  local pid. The one open path is `reconcile` -> `open_role`, run by `place` once and
  then by the single `place_loop` task (no SIGHUP reload, no deploy respawn here), so two
  concurrent opens of the role are not expected either. Unexplained.

Next steps: carry the holder through (an `AlreadyOffered` that keeps `Taken`'s
`GlobalPid`, or a `MARCH_SESSION_TRACE_HOSTED`-style trace line at the refusal in
`open_offer`) so the next sighting names the pid and creation; then compare it with the
offer actors creation 2 spawned. Check also whether a reconcile can run while an earlier
open's `Register` is still queued in a node actor busy with the first registry merge
(the claim would still be held).

## 2026-12-20: the refusal now names the holder (not a fix)

`SessionNode.open_offer` records `Taken(holder)` per (node, role index) before it returns
`AlreadyOffered(role)` (the constructor keeps its arity), and `SessionNode.refused_by(node, role)`
reads it back. `Topology.on_conflict` appends it to the report in brackets:

```
topology: <role>: cannot be offered on <node>: its endpoint name is held by <who>
  [holder of <endpoint name>: pid <local pid> on <node id>, creation <c>, bound|not bound now,
   the open offer of role R | the draining offer R#n | no offer Topology opened here] (...)
```

Pinned by `test/session/topology_conflict_holder.march` (a foreign holder) and
`test/session/topology_conflict.expected` (a holder that is another role's open offer).

What to look for at the next sighting of the topology_rejoin line:

- `creation 1`: the old incarnation's binding or a stale claim was still visible to creation 2,
  contrary to `visible`/`retire_stale` (see above). `reserve` reports a pending CLAIM with the
  CURRENT creation, so creation 1 can only come from a binding.
- `creation 2`, `bound`, and `no offer Topology opened here`: another creation-2 pid registered
  the name. Compare the pid with the offer actors creation 2 spawned (a first `open_role` whose
  `Register` won while Topology lost track of its offer).
- `creation 2`, `not bound now`: a pending claim whose `Register` the node actor had not
  processed yet, i.e. two opens of the role overlapping; check the reconcile-during-first-merge
  path noted above.
- `the open offer of role ...` / `the draining offer ...`: Topology itself holds the name; a
  role re-opened against its own offer.
