Hot-reload slot registration: three of the test gaps closed (2026-12-15)

Part of `specs/todos/2026-12-07-hcr-slot-registration-test-gaps.md`; the rest stays open there.

- **Non-hex sig hash.** `patch_sig_hash` (`runtime/march_reload.c`) accepted any 64 characters
  after a name in `__march_hcr_sigs`; forge's `so_declared_slots` (`is_hex64`) requires 64
  lowercase hex digits. The runtime now requires the same, so a line with a non-hex field is no
  declaration and an `ACTIVATE7` of that name answers `ERR unknown_name`. `hcr_evil.so` (built from
  `test/hcr_stub_so.c` with `HCR_STUB_EVIL`) lists `badsig_fn` with a `zzz…` hash, and `ph_ns_main`
  in `test/test_reload_activate4.c` uploads it and checks the name is refused. `hcr_stub.so` keeps a
  clean table, because forge's `so_declared_slots` reads it and refuses a whole table with such a
  line. With the check removed, the test fails (`badsig_fn got: OK …`).
- **Vacuous `i3 != i1`.** In `test_first_version_reclaim` (`test/test_dispatch.c`) FN3 always
  took the ring's free third index (`MARCH_MAX_LIVE_VERSIONS` is 3 and a free index is picked
  before a reclaim), so the check could not fail. It now says what it checks (the free index),
  and a new control, `test_first_version_reclaim_unpinned_control`, runs the same steps with no
  epoch pinned and shows FN4 then reclaims FN1's index. So the pinned test's `i4 == i2` check
  does depend on the pin.
- **Born unit with a full known ring.** Already covered: `ph_ns_wait_retry` batches
  `test_fn_epoch` (ring full) with `added_fn`, gets `WAIT`, and registers on the retry.
