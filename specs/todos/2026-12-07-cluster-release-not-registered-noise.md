`[P3]` A cluster release prints about 9,100 stdlib functions as "not registered" (2026-12-07)

On the control-plane path the recorder run prints `NOTE: 9129 function(s) have no slot on the node
and are not registered; they ship inside their callers:` followed by the list (stdlib internals,
`$jp0_...`), which buries the `registering N new function(s)` line. The ssh path against the old
manifest lists about 20. Looks like the `unreachable` computation in `Cmd_deploy_hot.activation_set`
against the recorder's `VERSIONS` view (`forge/lib/control_release.ml`).

Fix: compute `unreachable` against the manifest's `# slots` set on the recorder path, or cap and
summarise the list. Pin with a `test_cluster.ml` case on the recorder output.
