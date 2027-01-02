**Hash a module's interface and store its typecheck result (library part)**

First part of R3 in `specs/plans/2026-12-29-resident-compiler-plan.md`. Design:
`specs/features/typecheck-module-store.md`. Nothing uses it yet: `bin/stage_typecheck.ml` passes no store.

- `lib/typecheck/typecheck_journal.ml` records what the check of one module group writes to the shared
  tables, and does it again.
- `lib/typecheck/typecheck_modstore.ml` has the hash text, the renumbering of type variables and the
  stored form.
- `Typecheck.check_decls_stored` decides what may be reused and puts it back.

**A change to the checker.** What an actor's handlers ask of their types (`state.value + n` needs a number)
was left pending and decided at the end of the next function, in the next module if the actor came last. It
is decided with the actor now. Otherwise neither the actor's module nor the one after it could be stored.

**Checked by** `test/test_typecheck_modstore.ml`: 17 edits, each with the list of modules that must be
checked again, and after each one the state a reusing check ends in (every table, list and environment
entry, type variables by number) against a full check's.
