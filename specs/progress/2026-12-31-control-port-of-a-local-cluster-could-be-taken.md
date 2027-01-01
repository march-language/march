# Two processes of a local cluster could want the same port

2026-12-31. `forge run --processes` gives each process a free port. With a `[control]` section in topology.toml each
one also listens 1000 above it (`Topology_run.control_port_offset`). Nothing kept that second port free, so another
process could be given it. One of the two then failed to bind: "cluster_node: listen on 44953: tcp_listen: bind failed",
and `forge test --upgrade-from` ended with "the old version's reload servers never answered".

Seen in a local run of `test_upgrade_from.ml` ("the same patch through the control plane"): `app-1` had port 43953 and
`app-2` had 44953.

`Procs.free_ports ~also:OFFSET` reserves both ports of each process. Test: `test_procs.ml`, "a second port for each is
free too". It fails without the reservation.
