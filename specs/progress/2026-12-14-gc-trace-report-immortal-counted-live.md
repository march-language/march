# `gc-trace-report.py` counts an immortal cell as live (2026-11-13)

Found in ocap phase 2b Task 15. When the runtime incs a cell to `MARCH_RC_IMMORTAL` or above
before any `immortal` event for it is traced, `scripts/gc-trace-report.py` reports it as live
at exit. Treat a recorded rc >= `MARCH_RC_IMMORTAL` as immortal in the report.


## Fixed (2026-12-14)

`fold` in `scripts/gc-trace-report.py` marks an object immortal when an event records
`rc >= MARCH_RC_IMMORTAL` (`1 << 40`, `runtime/march_runtime.h`), not only on an `immortal`
event. Test: "report: a cell at the immortal count is not live" in `test/test_rc_trace.ml`, a
synthetic trace (fails on the old script). The same commit fixes
`specs/progress/2026-12-14-gc-trace-report-multithread-file-order.md`.
