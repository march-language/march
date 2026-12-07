`[P2]` HCR: register a new function's dispatch slot at hot deploy, without a restart

Hot code reload can swap the body behind an existing dispatch slot, but a function
added by a patch has no slot in the running binary's dispatch table (sized once, at
startup, from the name table the binary was built with), so a deploy that introduces
a new function needs a restart.

The plan makes the table growable: one accessor for a slot (`slot_at`), a base count
versus a live count, name-id allocation at deploy, and the reload-server protocol and
codegen changes that let a patch call functions the base binary never knew.

Design and task breakdown: `specs/plans/2026-12-07-hcr-runtime-slot-registration-plan.md`.

Progress: Task 1 (route all dispatch-table access through `slot_at`, add
`march_dispatch_count` / `march_dispatch_base_count`, move the id-to-name array into
the slot) is done; the rest is open.
Task 4 (patch images export `__march_hcr_resolve`, resolve their slot-id cells through
`march_dispatch_resolve_cell` and load them atomically; HCR ABI 6) is done.
Task 5 (the reload server: `ACTIVATE7` of a name the image declares in `__march_hcr_sigs`
registers it, `ERR bad_migrate` / `ERR duplicate_name` / `ERR slot_limit` / `ERR slot_alloc`,
the `SLOTS` verb, listings, digests and replay over grown slots, display epochs) is done.
Task 9 (end to end: `test/two_node/hot_new_slot`, four builds deployed to running nodes
with no restart: the plain path, the `--no-new-slots` carrier leg and its documented
limitation, the ssh path's retry after `ERR slot_limit`, and the control-plane path with a
full table on one node; `hcr_deploy reload` no longer waits for an `END` after `SLOTS`)
is done.
