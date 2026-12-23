# The stdlib-body skip skips nothing when a dependency has a `@[decreases]` site

**Filed:** 2026-12-23, from the A2 profile (`specs/progress/2026-12-23-refine-second-pass-reuse.md`).

`Refine_check.walk_final` leaves a hidden stdlib body out only when it comes after the last
decl that holds a termination-metric site (`term_sites`, rule 2 in
`specs/progress/2026-11-29-refine-skip-stdlib-bodies.md`). The stdlib is prepended to the
program, so one `@[decreases]` function anywhere in user or dependency code puts every stdlib
decl before the last site, and nothing is skipped.

Measured on forgepm with `march check` (the skip is requested there): `skipped_bodies = 0` in
both passes; the metric sites are in bastion (`json_escape.march`, `pubsub.march`,
`pubsub_model.march`, `topic_subs.march`) and `stdlib/set.march`. So on forgepm `march check`
and the `--hot-reload` compile walk the same bodies, and the plan's note that only the compile
walks the stdlib (`specs/plans/2026-12-21-compiler-speed-parallel-plan.md`, A2) does not hold
for this application.

What it costs: the stdlib's share of the final walk is about 0.2 s per pass on forgepm with a
warm VC cache (0.36 to 0.45 s over the two passes), all VC-cache hits. Small next to the
fixed work, so this is low priority.

To fix: rule 2 could keep only the decls that themselves hold a metric site, if a walk of a
decl without one cannot change a termination verdict. That needs the argument written down
and the refine oracle; the hot-reload case also needs the reflection frontier of the skipped
stdlib proofs (`Reflect_state.check_frontier`), which feeds the slot hashes
(`used_logic_hash_of_name`).
