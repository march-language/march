# `gc-trace-report.py` reports phantom live objects for multi-threaded programs (2026-11-16)

Found in ocap phase 4 Task 6 (actors and tasks under a frame). Each scheduler thread
buffers its own trace events, so `trace/gc/gc.jsonl` is not in event order. The report
folds the file in file order, so when an address is freed on one thread and reallocated
on another, a late-flushed `dec_ref`/`free` of the old generation lands after the new
`alloc`: the old object shows as "allocated before tracing ... LIVE" and the report exits 1
although nothing leaked. A 10,000-cycle spawn/kill/task program under a frame reported
1-20 such objects per run, changing from run to run. The raw lines show each of those
addresses freed in the end.

Sorting by `ts_ns` does not fix it: timestamps have 1 µs resolution on macOS, and
events from different threads still interleave wrongly. Options:
- a per-thread sequence number plus a global happens-before event at alloc/free;
- or, cheaply, a per-address balance mode: allocs + incs - decs - frees per address is
  the final count in any order.

`test/test_cap_runtime_slot.ml` (`test_spawn_cycles_no_leak`) uses the per-address
balance for this reason.

That per-address balance still leaves about 1 unbalanced authority-touched address per
10,000-cycle run (bound 16 in the test). It is unexplained: most likely a slot list still
held by the last killed actor's meta or proc, which are reclaimed lazily (deferred
`march_reclaim_retire` and the reap) after main returns. It does not grow with the cycle
count. The candidates were not traced one by one, so this is a guess.

## Fixed (2026-12-14)

Took the second option: a per-address balance. After the fold, `settle_balanced` in
`scripts/gc-trace-report.py` counts the `alloc` and `free` lines of each address. When an address
has at least one free and as many frees as allocs, none of its cells is live, whatever the line
order, so any generation still marked live is settled (a `settled` step in its history). An
address with more allocs than frees, or never freed, keeps its live objects, so a real leak is
still reported. Test: "report: a free written after the address's reuse is not a leak" in
`test/test_rc_trace.ml` (fails on the old script; it also pins that a real leak still exits 1).
The unexplained ~1 unbalanced address per 10,000 cycles in `test_spawn_cycles_no_leak` is
separate, and was not looked at.
