# `[P1]` A public function used before its module is checked is not checked against its definition (2026-12-21)

Found by the E2 audit, `specs/plans/audits/2026-12-21-typecheck-order-audit.md`.

Pass 1 binds an unannotated public `M.f` to a placeholder type variable. When `M` is checked,
`reconcile_qkey` (`lib/typecheck/typecheck.ml`) rebinds `M.f` to the definition's scheme; it
does not unify the placeholder with it. A body checked before `M` therefore accepts any use of
`M.f`, and the caller comes out over-general (`forall a. a -> String` for a function that takes
a `Conn`). The module ordering in `lib/typecheck/typecheck_reorder.ml` is what normally keeps
bodies from seeing a placeholder. It fails in four ways, each pinned by a fixture in
`test/typecheck_order/`:

1. the hard-cycle fallback emits a cycle of bare-type users, and every module waiting on it,
   after their callers (stdlib `HttpServer` ↔ `WebSocket`; also a false cycle when two modules
   define the same short type name, as depot's `Depot.Gate` and bastion's `Gate` do);
2. a module cycle shares placeholders that are never reconciled;
3. references inside an `impl`, an actor handler, a nested module, a `test`/`describe` block or
   through an `alias` create no ordering edge;
4. a library module that references the entry module, which is always checked last.

Today this makes 8 stdlib functions (`HttpStatic.serve`, `HttpCompress.response`, …) and 22
functions of forgepm's program more general than their bodies allow, and accepts ill-typed
calls through them.

Fix, in the order the audit proposes: make the complete-graph dependency order of
`MARCH_TC_DEP_ORDER=1` the default (removes 1 and 3; no corpus program changes acceptance),
reconcile placeholders at a cycle's boundary as `=2` does (removes 2), and order or reject
library-to-entry references (4). Then delete the scratch switch and promote the changed lines
of `test/typecheck_order/expected.txt`. A3 PR 4 (dependency typecheck layers) depends on the
first two.
