# Flake: a control-plane scenario "timed out waiting for: a leader"

**Seen** 2026-12-26 in `sanitize-gate (3)`, run 51991630547, scenario
`hcr_role_policy`. node-b's log held the cause:

```
control: cannot listen on port 33106: listen failed: tcp_listen: bind failed
```

A control-plane scenario puts each node's control API on the node's port +
1000 (`MARCH_CONTROL_PORT_OFFSET`). `scripts/two-node.sh` picks node ports
below the kernel's ephemeral range (32768 and up on Linux), because the kernel
gives those ports to outgoing connections. It did not count the offset, so a
node port from 31768 up put the API inside the range. That is about one pick
in thirteen. If a connection held the port, the API never came up and no
leader answered.

**Fix.** The highest node port is now 1000 lower, so the control port stays
below the range as well. All control-plane scenarios pick their ports there.

**Proof.** With the node ports fixed and node-b's control port bound by
another process, the scenario fails with the same log as in CI. With the fixed
harness it passes. `scripts/test-two-node.sh` draws 500 port sets and checks
every node port and control port against the range; it fails on the old limit.
