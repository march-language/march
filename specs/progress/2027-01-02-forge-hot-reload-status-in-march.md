# `forge hot-reload status` runs in March

2027-01-02. Part of phase 6 of `specs/plans/2026-12-30-forge-in-march-plan.md`, and the first use of the reload protocol from
March. It only reads.

Moved (`forge/march/`): `reload_client` (the requests `VERSIONS_DETAIL`, `PINS`, `COMPACT` and `SLOTS`, on one connection) and
`reload_status` (the table, where the servers differ, the epochs, the patch stack). The ssh tunnel moved from `observe_client`
into `remote`, and both clients use it. `forge deploy hot` will need the same client, with the requests that change a server.

One thing is kept on purpose. Servers of one `[[hot-reload.env]]` group have one name, and the OCaml code keeps the epochs and
the patch stack by name. So when two servers are called `eu`, both sections show what the last of them said.

The tunnel's socket is now always deleted. It was left behind when it led to a socket that is not there.

Tests: `forge/test/test_reload_status_march.ml`, against stand-in reload servers that answer in small pieces, and a stand-in
`ssh`: old servers, malformed lines, sizes around each half, three servers that differ, 3,000 functions, and a server that
hangs up at each request.
