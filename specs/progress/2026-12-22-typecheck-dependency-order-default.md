# A9: dependency-ordered typechecking is the default

Date: 2026-12-22. Plan: `specs/plans/2026-12-21-compiler-speed-parallel-plan.md` §4.1, package A9.
Evidence: the E2 audit, `specs/plans/audits/2026-12-21-typecheck-order-audit.md` (§7).

## What changed

- **Order.** `dependency_order_dmod_run` (`lib/typecheck/typecheck_reorder.ml`) always checks
  a run of sibling modules one strongly connected group at a time, groups in dependency order,
  over the complete reference graph (every declaration form, nested modules, aliases expanded,
  every import edge, the bare type/constructor edges). The old DFS-plus-Kahn order is kept only
  as the tie-break and as the order inside a group. This was the scratch switch's
  `MARCH_TC_DEP_ORDER=1`/`2` ordering; it removes the audit's root causes 1 (the hard-cycle
  fallback, including the false cycle from two modules defining the same short type name) and
  3 (references in impls, actor handlers, nested modules, tests and through aliases created no
  edge).
- **Reconciliation.** Pass-1 placeholders of unannotated public functions are created at
  level 0, so a caller checked before the definition cannot generalise over one. At each
  top-level group's boundary `close_dep_group` (`lib/typecheck/typecheck.ml`) unifies every
  placeholder of the group with one instance of its definition's scheme (a module cycle is a
  monomorphic binding group), closes the group's exported schemes, and drops stale qualified
  placeholder keys (`Channel.ChannelSocket.*` in the stdlib: a public type named like a sibling
  module re-exported that sibling's placeholders). This was the switch's mode 2; it removes
  root cause 2. `reconcile_qkey` still only rebinds the key; its comment points at the
  boundary step.
- **Cost.** The switch's boundary step walked every placeholder and the whole `vars` map per
  group (a cold stdlib check took 9.6 s against 7.5 s). It now walks only the group's keys (a
  range of the sorted map per member) and indexes placeholders by short name: the cold check
  is back to 7.3–7.8 s, and the stdlib's 2880 public schemes are identical to the switch's
  mode 2 output.
- **The REPL/LSP path.** `check_module_with_env` now resets the placeholder registry and
  registers its own unannotated placeholders, so a check there reconciles its own
  placeholders and never an earlier check's.
- **The switch is gone.** `MARCH_TC_DEP_ORDER` is no longer read; the stdlib typecheck cache
  key and the `--check` cache bypass list lost it. `MARCH_TC_ORDER_TRACE=FILE` stays as a
  diagnostic (it bypasses the `--check` cache); its `order-today` event is now `order-dfs`, and
  a function's own key never rebound by its definition is reported as `unbound-placeholder`.
- **Fixtures.** `test/typecheck_order/run.sh` checks each program once and also prints the
  source line the first diagnostic points at. `expected.txt`: the seven fixtures for root
  causes 1–3 are rejected with the mode-2 diagnostics the audit recorded (`hard_cycle`:
  expected `TicketT` but got `String`; `module_cycle`: expected `Int -> Int` but got
  `String -> Int`, at `inc`'s definition; the five `unread_*`: expected `String` but got
  `Int`, at the ill-typed call). `entry_referenced` (root cause 4) is still accepted.

## Evidence

See the PR body for the oracle runs (types oracle after type-variable renumbering, IR oracle
diff summary), the error corpus, `stdlib_march` and the compiler suite.

forgepm itself could not be checked here: its registry dependencies (beacon, silo,
beacon-*, depot 0.9.0) come from forgepm.org, which this environment's network refuses. In its
place, bastion `8be09b6`, conduit `a15cea4`, march_doc `8b1a5f0` and depot `v0.9.0`
(`2482672`, the depot forgepm's lock resolves) were checked with `march check --library` over
their `lib/`, depot on `MARCH_LIB_PATH`, with the base and the branch compiler: same exit code
and byte-identical diagnostics for all four (bastion exits 1 in both: refinement lemmas, no
z3 in the container). Scheme changes: bastion's `Bastion.Test.Depot.*` (six functions, e.g.
`active : forall a. a` → `Bool`), `TypedMiddleware.get_session_value` (`forall a b c. c -> b
-> a` → `Conn -> String -> Option(String)`) and `put_session_value` get their specific type,
and `Bastion.JS.add_event_listener`'s free variable is quantified (the audit's artefact).
None in depot, conduit or march_doc.

## Open

Root cause 4 (a library module calling the entry module); fixed since,
`specs/progress/2026-12-21-typecheck-order-dependence.md`.
