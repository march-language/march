`[P3]` A cluster release prints about 9,100 stdlib functions as "not registered" (2026-12-07)

On the control-plane path the recorder run prints `NOTE: 9129 function(s) have no slot on the node
and are not registered; they ship inside their callers:` followed by the list (stdlib internals,
`$jp0_...`), which buries the `registering N new function(s)` line. The ssh path against the old
manifest lists about 20. Looks like the `unreachable` computation in `Cmd_deploy_hot.activation_set`
against the recorder's `VERSIONS` view (`forge/lib/control_release.ml`).

Fix: compute `unreachable` against the manifest's `# slots` set on the recorder path, or cap and
summarise the list. Pin with a `test_cluster.ml` case on the recorder output.

## Fixed 2026-12-15

Both parts of the suggested fix, in `forge/lib/cmd_deploy_hot.ml`:

- `activation_set`: with no `prior` manifest (the recorder path) every
  function counted as changed, so `unreachable` was every function without
  a slot. Then only names in the manifest's `# slots` set count: those are
  the functions a node could have had a slot for.
- The NOTE is built by a new pure function, `not_registered_note`: the
  header with the full count, at most 20 names, then `... and N more`.

The header text is unchanged, so the two-node `hot_new_slot` scenario's
greps still match.

Tests (`forge/test/test_deploy_plan.ml`): "no prior manifest: only slot
names are unreachable" (the old code also listed the fixture's
`$lam1$apply`) and "the not-registered note is capped". Unit tests, not the
`test_cluster.ml` recorder-output case the todo suggested: both changes are
in pure functions, and a recorder run needs a cluster.
