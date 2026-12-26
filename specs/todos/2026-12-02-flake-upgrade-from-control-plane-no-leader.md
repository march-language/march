# `[P3]` Flake: `test_upgrade_from` case 2's control plane never had a leader

**Seen** 2026-12-02, once, in `dune build --root . @forge/test/runtest` on the branch that runs
`forge build`'s orphan check alongside the compile (`claude/forge-build-concurrent-check`), on a
machine at load average ~30-40 from other sessions. Green on the one re-run, alone (161 s), and
green in the same alias on the branch before it.

Case 2 ("the same patch through the control plane") built and started HEAD, then:

```
[upgrade_traffic] upgrade traffic: a session on new code that spawns a task, reads the old Vault and starts a session: got 1002, want 1111
[app-2] control: no session with a leader: session_node: no access point for role 2: no access point is registered
[app-1] control: no session with a leader: session_node: no access point for role 2: no access point is registered
the deploy failed: the control plane: the control plane never had a leader hearing from every process
```

1002 is the old body's answer: the patch was never delivered, because the deploy went through a
control plane that never elected a leader. The other cases, which deliver the same patch without
the control plane, passed in the same run.

**Next time it happens:** keep the sandbox (`--sandbox none`) and read both nodes' logs for when
role 2's access point registers relative to the leader's deadline; run the case alone under
`stress` to see whether load alone reproduces it.

**A likely cause** (2026-12-26, not confirmed for this test). `hcr_role_policy` under
`two-node.sh` failed with the same "no access point for role 2" line because one node could not
bind its control API: that port is the node's port + 1000, and an outgoing connection held it
(`specs/progress/2026-12-26-flake-two-node-control-port-in-ephemeral-range.md`). This test starts
its nodes through `forge run`, whose ports come from `Procs.free_ports`: the kernel hands them
out of the ephemeral range, and nothing checks that port + 1000 (`Topology_run.control_port_offset`)
is free. Look for `control: cannot listen on port` in the nodes' logs. If it is there, pick ports
whose control port can be bound too.
