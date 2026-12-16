`[P3]` Test gaps left by runtime slot registration (final review, 2026-12-07).

None of these is a known bug; each is a path the tests do not pin:

- `MARCH_HCR_SLOT_ALLOC` through `COMMIT_BATCH`: only `ERR slot_limit` is driven through a batch
  (`test/test_reload_activate4.c`, `ph_ns_slot_limit`).
- Replay of a mixed batch, one born unit and one known function together.
- The handle a registration records is never read back by a test.
- `march_dispatch_note_image`: a failed `realloc` over-counts `images` in `SLOTS`; untested.

Done 2026-12-15 (see `specs/progress/2026-12-15-hcr-slot-registration-test-gaps-part-1.md`): the
vacuous `i3 != i1` check, the non-hex sig hash (the runtime now refuses it, as forge does), and a
born unit in a batch whose known ring is full (already covered by `ph_ns_wait_retry` in
`test/test_reload_activate4.c`, which waits and then registers). The items above are still open.
