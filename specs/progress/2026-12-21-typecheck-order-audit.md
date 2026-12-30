# E2: typecheck order-dependence audit

Date: 2026-12-21. Plan: `specs/plans/2026-12-21-compiler-speed-parallel-plan.md` §5, package E2.
Report: `specs/plans/audits/2026-12-21-typecheck-order-audit.md`.

## What landed

- A scratch switch, off by default: `MARCH_TC_DEP_ORDER=1` checks sibling modules one
  strongly connected group at a time in dependency order and generalises at each group's
  boundary; `=2` also reconciles a group's placeholders with their definitions.
  `MARCH_TC_ORDER_TRACE=FILE` records pinned placeholders, groups and final public schemes
  (`lib/typecheck/typecheck_reorder.ml`, `close_dep_group` in `lib/typecheck/typecheck.ml`).
- `test/typecheck_order/`: eight multi-module programs, each an ill-typed call that today's
  module order accepts, pinned in all three modes by a `runtest` diff.
- The report: how order is decided today, every difference classified per corpus, four root
  causes, proposals, and the fallback rule A3 PR 4 can use.

## Result

No program in the types oracle, `test/errors`, the stdlib, forgepm or its four dependencies
changes acceptance or diagnostics under the switch. 30 public functions (8 stdlib, 22 in
forgepm's program) get a more specific type. Six dependency functions get a different type
standalone than inside forgepm today, none in dependency order.

Follow-up, fixed since: `specs/progress/2026-12-21-typecheck-order-dependence.md`.
