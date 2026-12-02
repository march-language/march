`[P2]` Object capabilities phase 8: capture checking (2026-11-12)

Implement the static layer of the ocap design: capture sets on function types and on
values that hold function values or scoped handles, inferred everywhere except public
signatures; scoped-handle escape checking; the public-signature rule with the stdlib
migration and `forge fix`. Unblocked: phase 4 (run-time authority) landed 2026-11-17
(`specs/progress/2026-11-15-ocap-p4-runtime.md`).

Design: `specs/2026-11-11-ocap-capture-checking-design.md` (approved 2026-11-12). It ships
in three steps, 8a (inference and display, no new errors), 8b (`scoped` parameters and
escape), 8c (public signatures). Parent design: `specs/2026-11-10-object-capability-design.md`
§13 and the phases table in §17.

**Done (2026-12-01).** 8c-2 is done: `specs/progress/2026-12-01-ocap-p8c2-bare-arrows.md` (a bare arrow in a public signature captures nothing, rule 4, machine fixes, the stdlib migration, warnings in dependency code). Phase 8 is complete; what is left has its own todo: the handle-borrow error (`2026-11-25-ocap-p8c-handle-borrow-rule.md`), callers seeing the written scheme, written sets on interface methods, and fixes for an arrow inside a type argument (the three `2026-12-01-ocap-*` todos).

**Status (2026-11-30).** 8c-1 is done: `specs/progress/2026-11-30-ocap-p8c1-written-signatures.md` (written sets, rules 2 and 3 where a set is written, the handle-borrow warning). Open: 8c-2 (a bare arrow captures nothing, rule 4, the stdlib migration, `forge fix`).

**Earlier status (2026-11-25).** 8a is done: `specs/progress/2026-11-24-ocap-p8a-capture-sets.md`
(inference, hover, `march --dump-captures`, the soundness oracle; no new errors). 8b is done:
`specs/progress/2026-11-25-ocap-p8b-scoped-escape.md` (`scoped` parameters, the
`capture_escape` error, the three stdlib opens). Open: 8c, which also takes the
definition-site rule for handle parameters that 8b deferred
(`specs/todos/2026-11-25-ocap-p8c-handle-borrow-rule.md`).
