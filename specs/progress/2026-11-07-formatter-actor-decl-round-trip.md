`[P3]` Formatter: actor declarations do not round-trip

Filed while fixing #1174 / #1175 (`specs/progress/2026-11-07-formatter-no-placeholder-text.md`).
`march fmt` now re-parses its output and refuses to write a file whose AST changed. A sweep
over copies of `test/**/*.march` with that check showed that most remaining refusals are
`actor` declarations. `emit_decl`'s `DActor` case (lib/format/format.ml) prints `state`,
`init`, the `on` handlers and `on_stop`. It does not print these `actor_def` fields:

- `actor_supervise` (a `supervise do ... end` block);
- `actor_mailbox` (`mailbox N policy`);
- `actor_compat` (`@compat`) and `actor_invariant` (`@invariant`);
- `actor_remote` (`@[remote]`);
- the actor's visibility.

Before the round-trip check, `march fmt` deleted these silently. Now such a file is reported
(`not formatted: the formatted output parses to a different program`) and left unchanged.
The actor cases in the sweep include `test/native/supervisor_*.march`,
`test/native/actor_*.march`, `test/cap_mock/cap_mock_supervised*.march` and
`test/hcr_migration_check/check_fns.march`.

Done when each field prints in its surface syntax and those files pass the round-trip check
(`check_roundtrip` in `test/test_fmt.ml` is the harness).

## Fixed (2026-12-14)

`emit_decl`'s `DActor` case (lib/format/format.ml) prints every `actor_def` field, in the
order the grammar takes it: `@invariant(...)`, `@compat(...)`, `@[remote]`,
`@[stdlib_internal]`, then `state`, `init`, `mailbox N policy`, `migrate`, the `supervise`
block (strategy, `max_restarts N within S`, `backoff` when not the default, each child with
its init arguments and any `restart` / `shutdown` modifier), handlers and `on_stop`. It also
always prints `state { ... }`: the grammar requires it, and an empty state printed nothing.
The visibility is not printed because the parser makes every actor `Public`.

The listed files: of 56 (`test/native/supervisor_*`, `test/native/actor_*`,
`test/cap_mock/cap_mock_supervised*`, `test/hcr_migration_check/check_fns.march`,
`stdlib/node_queue.march`, `stdlib/cluster_node.march`), the old formatter refused 23 and the
new one refuses none.

Tests: `test/test_fmt.ml` group "actor round-trip", 8 cases (one per field family). All 8 fail
on the old formatter.

Found on the way, and fixed in a follow-up commit: `@invariant(...)` followed by `@[remote]`
lost `remote` in the parser itself (lib/parser/parser.mly, the `AT; INVARIANT; ...; attrs;
actor_decl` rule set compat and internal but not remote), so such an actor got no remote
dispatch. The rule now sets `actor_remote` too. The round trip cannot see this (both parses
drop it), so `test/test_fmt.ml` "@invariant keeps @[remote]" checks the parsed field; it fails
on the old parser. No syntax changed, so the tree-sitter grammar is unaffected.
