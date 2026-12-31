# A library module's call into the entry module was not checked against its definition (2026-12-21)

Superseded 2026-12-31: such a call is refused ([entry_module_reference](2026-12-31-library-refers-to-entry-module.md)).

**Fixed 2026-12-30** by the early-use check
(`specs/progress/2026-12-28-early-use-of-a-generic-function-unchecked.md`): a call to
`Entry.f` from a library module is remembered and compared with `f`'s definition when the
entry is checked. `entry_referenced` is refused at the call. `module_cycle` was refused
already; its error is now at the wrong call instead of at the definition of `inc`.

The original entry:

Found by the E2 audit, `specs/plans/audits/2026-12-21-typecheck-order-audit.md` (root cause 4).
Root causes 1–3 of that audit were fixed by A9
(`specs/progress/2026-12-22-typecheck-dependency-order-default.md`); this one is left.

The entry module's declarations are unwrapped and checked after every sibling module
(`bin/main.ml`, `extra_decls @ entry decls`), so a library module that calls `Entry.f` sees
`Entry.f` as its pass-1 placeholder. Dependency order covers sibling modules only, and the
group-boundary reconciliation (`close_dep_group` in `lib/typecheck/typecheck.ml`) never runs for
the entry, so the placeholder is never compared with `f`'s definition: an ill-typed call is
accepted. Fixture: `test/typecheck_order/entry_referenced` (still `exit=0` in
`test/typecheck_order/expected.txt`). Since A9 the placeholder is pre-bound at level 0, so the
caller is no longer generalised over it, but the call itself is still unchecked.

The audit found no library-to-entry reference in the stdlib, forgepm or its dependencies.

Fix, either of:
- include the entry module in the sibling graph (check it in its group, reconcile at the
  boundary); or
- unify a pinned placeholder with an instance of the definition's scheme in `reconcile_qkey`
  when the definition is checked, which covers the entry and nested modules too; or
- report a library-to-entry reference as an error (a library layer cannot see an application's
  entry module once A3 caches layers).

Done when `entry_referenced` is rejected with a type mismatch and its line in `expected.txt`
changes.
