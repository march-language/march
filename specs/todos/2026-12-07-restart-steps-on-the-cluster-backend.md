`[P2]` Restart steps on the cluster (control-plane) backend (2026-12-07)

A restart-class step cannot be done by a node to its own process, so the cluster backend prints
`NEEDS SSH` and forge runs it over ssh (`docs/hot-code-reload.md`, "Through the in-cluster control
plane"). A cluster without ssh access cannot take a base-image change, compaction included.
The cluster backend also has no slot line in `forge hot-reload status` and never triggers the
near-full compaction (`cluster_node_status` sets `reload = None`).

Questions for a plan: a supervisor outside the node (systemd unit, the host agent) that the
control plane may ask to restart a node onto a staged base image; reporting `SLOTS` through the
control API's relayed read verbs.
