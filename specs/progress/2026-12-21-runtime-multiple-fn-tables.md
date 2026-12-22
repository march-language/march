Runtime accepts more than one function table (2026-12-21)

Package B0 of the compiler-speed plan
(`specs/plans/2026-12-21-compiler-speed-parallel-plan.md`). A program emitted as
several LLVM units registers one function table per unit; until now the runtime
kept exactly one, and a second `march_fn_table_register` call replaced the first.
Nothing changes for a program that registers one table, which is every program
today: the compiler still emits a single call, and `scripts/ir-oracle.sh` shows
no IR change.

**Before.** `runtime/march_runtime.c` held one table in four globals
(`g_fn_table`, `g_fn_table_len`, `g_fn_text_end`, `g_fn_sorted`).
`march_fn_table_register` stored to them with plain writes. One
`pthread_once` (`g_fn_sort_once`), run from `fn_table_lookup` and
`fn_table_usable`, copied and sorted the table on the first lookup. A table
registered after that first lookup was never sorted, and its length and end
bound were then applied to the old sorted copy.

**Now.** Each registration appends a `march_fn_unit` with its own table, text
end bound, sorted index and state. Units are prepended to an atomic list head
(`g_fn_units`) and never removed or changed once published, so a lookup walks
the list without a lock. A unit is indexed by the first lookup that reaches it
(still lazy: only a crash report reads the tables), guarded by its own atomic
state checked twice around `g_fn_units_mu`, the mutex that also serialises
registration. A unit registered after the first lookup is therefore indexed by
the next one. `fn_table_lookup` returns the entry of the unit whose
`[lowest function, text end)` contains the PC; a PC in the gap between two
units, or at a unit's end bound, resolves to nothing.

Details:
- A unit whose end marker is not above its last function is unusable, as
  before, and is skipped on its own; the other units still resolve.
  `fn_table_usable` is true when at least one unit is usable.
- An empty table or a NULL length registers nothing. Registering a table
  pointer a second time is a no-op.
- Readers: `diag_frames_from_table` (the `Diagnostics` crash observers' frame
  list, through `diag_frames_list`) and `failure_report` (the panic report's
  call list). Both run on the panicking thread, which can be any scheduler
  thread. No signal handler reads the tables.
- `march_fn_table_resolve(pc, &name, &file, &line)` is exported for the test.
- `march_rc_sites_register` and `--rc-trace` are unchanged. RC-trace site IDs
  restart at zero per unit (`lib/tir/llvm_rc_trace.ml`), so `--rc-trace` builds
  stay single-unit until there is a global site-ID design.

Not handled: two units whose address ranges overlap (a linker interleaving
their functions). The most recently registered unit whose bounds contain
the PC answers. B3 should check that each unit's text is contiguous on both linkers,
or the per-unit end marker means nothing there.

Test: `test/test_fn_table.c` (dune rule `test_fn_table_runner`, alias
`runtest`). Ten scenarios, each in a forked child because registration is
process-global: no table; one table; two tables in either registration order,
with PCs in each, in the gap and at both exclusive end bounds, looked up
repeatedly; a table registered after the first lookup; an unusable table beside
a good one; empty and NULL-length tables; a table registered twice; first
lookups racing from eight threads; registration during lookups.
