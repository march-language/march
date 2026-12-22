# A supervised child's record stays live after each restart

`[P3]` Found by `test/native/kill_replies.march` (4000 kills of supervised children). With the
handler's own references released, exactly one object per restart stays live: the dead child's
actor record (`<Actor>_spawn:march_alloc`, final rc 1 in `scripts/gc-trace-report.py`). An actor
killed without a supervisor releases its record.

Done when `kill_replies` reports 0 objects left per kill. Update its `.expected`.
