HCR: a function new since the last restart gets its dispatch slot at hot deploy (2026-12-07)

Before: a function added after a node started had no dispatch slot in the running binary (the
table was sized once, from the base build's name table), so `forge deploy hot` either shipped it
only inside its slotted callers (the carrier path) or planned a restart.

Now `forge deploy hot` / `forge deploy` register it. Design and task breakdown:
`specs/plans/2026-12-07-hcr-runtime-slot-registration-plan.md` (D1-D10, D7a); the user-facing
description is `docs/hot-code-reload.md` "Functions new since the last restart".

What landed, by area:

- **Dispatch table** (`runtime/march_dispatch.c/.h`): `slot_at`, `march_dispatch_count` /
  `base_count`; ids from `base_count` up live in 1024-slot chunks behind a fixed directory
  (limit `MARCH_DISPATCH_MAX_SLOTS` = 1048576, test knob `MARCH_TEST_DISPATCH_MAX_SLOTS`); readers
  acquire-load the count. Registration is reserve, stage and commit the first version at ring
  epoch 0 (`born_epoch` is what every view shows), then publish the name, so a named slot is never
  vacant. `march_dispatch_note_image` / `mapped_images`, `march_dispatch_display_epoch`.
- **Patch images** (`lib/tir/llvm_*`, `hcr_abi.ml`): HCR ABI 6; the image exports
  `__march_hcr_resolve`, its slot-id cells are atomic and stored through
  `march_dispatch_resolve_cell`.
- **Activation** (`runtime/march_runtime.c` `march_hcr_activate`): born units, step-0 capacity and
  duplicate-name guards, `MARCH_HCR_SLOT_LIMIT` / `SLOT_ALLOC`, resolve after publish.
- **Reload server** (`runtime/march_reload.c`): `ACTIVATE7` registers a name the image declares in
  `__march_hcr_sigs`; `ERR bad_migrate`, `ERR duplicate_name`, `ERR slot_limit <used> <max>`,
  `ERR slot_alloc`, all passed through `COMMIT_BATCH`; the `SLOTS` verb (one line, no `END`);
  `VERSIONS` prints `baseline (none)`; listings, digests, observe `EPOCHS`/`WHICH`/`SOURCE` and
  replay cover grown slots; the running-code digest is recomputed after a registering batch.
- **forge**: `activation_set` (registered / carriers / unreachable), `so_declared_slots`,
  `--no-new-slots`, the 256-entry batch check, the ssh retry on the carrier path after
  `ERR slot_`, the cluster halt advice, the planner treating a new function as a hot patch
  ("registered at deploy"), `forge hot-reload status` "Slots:" line, compaction at 90% full.
- **Tests**: `test/test_dispatch.c`, `test/test_reload_activate4.c` (`new-slots`),
  `test/test_hcr_migrate_order.c`, `forge/test/test_deploy_plan.ml`, `test_cluster.ml`,
  `test_reconcile.ml`, and the end-to-end `test/two_node/hot_new_slot` (plain path, carrier leg,
  ssh retry, control-plane full table).

Known limitations and follow-ups are in `docs/hot-code-reload.md` "Current limitations" and:
`specs/todos/2026-12-07-zero-downtime-restart-for-one-host-pools.md`,
`2026-12-07-actor-state-across-a-base-image-restart.md`,
`2026-12-07-restart-steps-on-the-cluster-backend.md`,
`2026-12-07-compaction-trigger-without-a-deploy.md`,
`2026-12-07-reload-server-sigpipe.md`,
`2026-12-07-cluster-release-not-registered-noise.md`,
`2026-12-07-affected-sh-rule-for-dispatch-tests.md`,
`2026-12-07-hcr-impl-hash-churn-on-added-function.md`,
`2026-12-07-hcr-slot-registration-test-gaps.md`.

Final-review fixes: the plan's `added:` line names only functions with a slot in the new build
as "registered at deploy" (the rest are listed as shipping inside their callers); the planner
registers nothing for a manifest the executor sends without `ACTIVATE7`
(`Deploy_plan.registers_new_slots` reuses `Cmd_deploy_hot.chooses_activate7`);
`slots_nearly_full` is false for `max = 0`; `ABI_QUERY` skips a slot with no version instead of
stopping the listing; a batch refused for `slot_limit`/`slot_alloc` audits only its born units
as `err_slot_*` and the rest as `err_batch`.

Names over 255 characters (found by the forgepm validation, which has 300-500 character
generated names; pre-existing): `runtime/march_reload.c` parsed request names into 256-byte
buffers (the `ACTIVATE`-`ACTIVATE7` parsers, `parse_signed_fields` for `stack_push` and replay,
the release-refusal audit, `march_staged.name`, the v1 `signed_msg[640]`) and formatted
`VERSIONS` / `VERSIONS_DETAIL` / `ABI_QUERY` lines into 512/1024-byte buffers, and `write_safe`
dropped a clamped line's newline. Now: `MARCH_HCR_NAME_MAX` (`RELOAD_LINE_MAX / 4`, 4096 with
the NUL) bounds a name, checked before scanning (`ERR name_too_long`, never a misparse);
staged names are heap copies; name-bearing reply lines go through `wprintf` (heap when long);
`write_safe` keeps the newline when it clamps; activation `ERR` lines name the function whole
(`HCR_RESP_MAX`); the migrate/on-stop symbol buffers fit a full name. The observe plane's
`WHICH`/`SOURCE` take `MARCH_OBSERVE_FN_NAME_MAX` (2048) instead of 256. Pinned by
`test/test_reload_activate4.c` `ph_ns_long_name` / `ph_ns_long_name_replayed` (a 704-character
name from `test/hcr_stub_long_name.h`, exported by `test/hcr_stub_so.c`).
