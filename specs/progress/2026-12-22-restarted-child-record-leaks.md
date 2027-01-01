# A supervised child's record stays live after each restart

`[P3]` Found by `test/native/kill_replies.march` (4000 kills of supervised children). With the
handler's own references released, exactly one object per restart stays live: the dead child's
actor record (`<Actor>_spawn:march_alloc`, final rc 1 in `scripts/gc-trace-report.py`). An actor
killed without a supervisor releases its record.

Done when `kill_replies` reports 0 objects left per kill. Update its `.expected`.

## Fixed (2027-01-01)

`march_respawn_child` calls the child's spawn thunk, which returns the new record with one
reference for its caller, as `spawn` does for a March caller. The actor table takes its own in
`march_spawn_common` and drops it at the child's death. The restart never released the one it was
handed, so that one kept the record. It releases it now, after the supervisor's state names the
replacement. No caller used the function's return value, so it returns nothing.

`kill_replies` reports 0 objects left per kill, also under ASan with `MARCH_UNWIND=stop` and
`all`.
