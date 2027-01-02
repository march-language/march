# `forge topology status` runs in March

2027-01-02. Part of phase 6 of `specs/plans/2026-12-30-forge-in-march-plan.md`: the reading half of the reconciler
(`forge/lib/reconcile.ml`).

`forge/march/topology_status.march` finds the nodes, asks each one, and prints the report. The nodes are the processes of a
running `forge run --processes` (`.forge/run/state.json`), or the hosts of an overlay with `[backend] kind = "ssh"`. Over ssh it
also compares the running code with what forge last deployed. `forge status` in a topology app prints the same report and then
the observe line of each node; before this, it went back to the OCaml code.

`reload_client` got `details`: the questions of `forge hot-reload status` and `HCR_INFO`, with a limit on the wait for an
answer (3 s here, 10 s through a tunnel, as in OCaml).

- March cannot send signal 0, so whether a process runs is asked with `kill -0` in a shell.
- A damaged `state.json` or hosts file gives the same exit status with other words.
- When the toolchain has no `march topology-index`, the program ends with status 3 and the OCaml code answers.

Not moved: `topology apply`, and the parts of the reconciler that push a topology.

Tests: `forge/test/test_topology_status_march.ml`, against stand-in nodes and a stand-in `ssh`.
