`[P3]` Test gaps left by runtime slot registration (final review, 2026-12-07).

None of these is a known bug; each is a path the tests do not pin:

- `MARCH_HCR_SLOT_ALLOC` through `COMMIT_BATCH`: only `ERR slot_limit` is driven through a batch
  (`test/test_reload_activate4.c`, `ph_ns_slot_limit`).
- Replay of a mixed batch, one born unit and one known function together.
- `test/test_dispatch.c`: the `i3 != i1` check is vacuous (it cannot fail as written).
- The handle a registration records is never read back by a test.
- `march_hcr_activate` (`runtime/march_runtime.c`) skips the `march_dispatch_can_stage` check for
  a born unit; no test covers a born unit in a batch whose known slots are full.
- `patch_sig_hash` (`runtime/march_reload.c`) accepts any 64 characters as a sig hash; forge's
  `so_declared_slots` requires 64 hex digits (`is_hex64`). Neither a non-hex field nor the
  disagreement is tested.
- `march_dispatch_note_image`: a failed `realloc` over-counts `images` in `SLOTS`; untested.
