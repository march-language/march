# Control plane: `STATUS` kept a node's failure after a later release succeeded (2026-12-16)

From `specs/todos/2026-09-22-dd-step12-control-plane.md` (12b leftovers; the rest stays open).

`Control.leader_report` keeps a failure the leader knows for a node when a report omits it,
so a report sent before the failure cannot erase a halt. It kept it for ever: the agent
forgets its failure when a later order succeeds (`remember`), its reports then carry none,
and the leader put the old one back on every report. `STATUS` showed the node as failed in a
release that was long over.

Fix (`stdlib/control.march`, `leader_report`): the known failure is kept only while the
report's `seq` (the newest release the node holds) is not above the failure's `seq`. A report
with a higher `seq` and no failure cannot predate the failure, and means an order of the
newer release succeeded on the node. A failure the node itself reports is always shown.
Halting is unchanged: `failed_step` only ever looked at failures of the held release.

Test: `test/stdlib/test_control.march`, "a known failure outlives a report sent before it,
but not the node's success in a later release" (fails without the fix).
