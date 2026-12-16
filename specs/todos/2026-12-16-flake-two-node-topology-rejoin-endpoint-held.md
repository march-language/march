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
