`[P3]` A compaction trigger that does not need a `forge deploy` run (2026-12-07)

Compaction (`--compact`, `compact_after = N`, and the near-full slot table at
`added * 10 >= max * 9`) is decided only inside a `forge deploy` run on the ssh backend, from the
stack length and `SLOTS` the nodes report. A node that is not deployed to for a long time never
compacts, and the cluster backend never does (no slot or stack data).

Questions for a plan: a periodic `forge deploy --plan`-style check in CI, an alert from the
node itself (a `hot-reload status` threshold or an observe finding), or the node refusing
registrations early with a clear message.
