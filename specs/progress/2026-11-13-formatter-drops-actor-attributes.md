`[P3]` The formatter drops an actor's attributes, including `@[stdlib_internal]` (2026-11-13)

Found by the ocap phase 2b final re-review (m3,
`.superpowers/sdd/2026-11-10-ocap-p2-handles-plan/final-rereview.md`). The `DActor` arm of
`lib/format/format.ml` prints no attributes: `@[remote]`, `@[compat:...]` and
`@[invariant(...)]` were already lost (the AST keeps them only as `actor_remote`,
`actor_compat`, `actor_invariant`), and now `@[stdlib_internal]` (`actor_internal`), which
is a gate: formatting `stdlib/node_queue.march` or `stdlib/cluster_node.march` would
silently reopen `NodeQueue.Writer`, `ClusterNode.CtlWriter` and
`ClusterNode.ClusterNodeActor` to user code. Nothing in CI formats the stdlib, so it is
latent.

Expected: the formatter prints the attributes it can reconstruct from those fields, and a
round-trip test over an attributed actor pins it.

## Fixed (2026-12-14)

With specs/progress/2026-11-07-formatter-actor-decl-round-trip.md: the formatter prints
`@invariant(...)`, `@compat(...)`, `@[remote]` and `@[stdlib_internal]` from `actor_invariant`,
`actor_compat`, `actor_remote` and `actor_internal`. `stdlib/node_queue.march` and
`stdlib/cluster_node.march` now round-trip, keeping their `@[stdlib_internal]` gates. Pinned
by the "actor attributes" and "actor invariant with compat and internal" cases in
`test/test_fmt.ml`.
