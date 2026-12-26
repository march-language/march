# A second refinement pass on every build: keep the metric certificates between builds?

**Filed:** 2026-12-25, from the second A2 profile
(`specs/progress/2026-12-25-refine-stage-fixed-work.md`). **Needs a design decision**; nothing
here was implemented.

Every program that depends on bastion runs the refinement pass twice
(`specs/todos/2026-12-23-refine-late-certificate-reruns-whole-check.md`): the first pass exists
to find out that ten of bastion's `@[decreases]` functions get a metric certificate, the second
checks the program with those ten reflected. The first pass's diagnostics are thrown away.

After the 2026-12-25 change the first pass is about 3.7 s and the second about 2.1 s of a 5.9 s
stage on a forgepm body edit (warm VC cache, zero solver queries). The first pass is the larger
one because it builds the termination graph and the interpreter environments the second one
uses again.

What a cache could do: remember, for a dependency whose sources did not change, which spans the
last build certified (`Refine_term.last_certs` filtered as `Refine_check.check_module` filters
`late`), and seed `Refine_reflect.seed_certs` with them before the first pass. One pass would
then be enough when nothing changed: up to 3.7 s of the compile's refinement and the same again
in the `march check` that `forge build` runs beside it.

Why it is a decision and not a patch:

- **A seeded certificate is trusted, not proved, in the pass that uses it.** Today each
  certificate is proved in a pass that does not have the function's own equation
  (`Refine_check.nonreflecting_spans`' comment). With a seed from an earlier build, the pass
  that would prove it already reflects the function. The proof has to be shown to be the same
  obligation with or without the equation, or the seeded pass has to prove the metric sites
  with the function's symbol withheld.
- **The key.** A certificate depends on the metric sites' VCs, so on everything those bodies
  read: the callees' verified postconditions, the lemmas in scope, the other reflected
  functions, z3's identity and limits. The VC cache keys each query on its text; a certificate
  would need the set of queries that decided it (or the digest of the dependency's sources and
  of everything it imports, which is what the lemma manifest does for stdlib lemmas).
- **Where it lives.** The compile path does not trust any cross-build verdict today except
  through the VC cache, which is per query and keyed on the query. `--hot-reload` builds read
  slot hashes that include the logic a function used (`used_logic_hash_of_name`), so a seed
  that changes which pass reflects what must leave those hashes the same.

## 2026-12-26: numbers after the third round, and a design that proves the seed

Still not implemented. Numbers from `specs/progress/2026-12-26-refine-install-shared-analysis.md`
(forgepm body edit, warm VC cache, zero solver queries): the stage is 6.75 s, the first pass
about 4.2 s and the second about 2.5 s. The first pass holds work a single pass would still
do (the termination graph 0.55 s, the interpreter environments about 0.8 s), so one pass
would cost about what the first costs today and the saving is the second pass: **about 2.5 s
of the compile's refinement stage and the same in `march check`**. `forge build` runs the two
side by side, so its wall time would drop by about that much once, not twice: roughly 2.5 s of
31 s.

A way to seed without trusting, which answers the first objection above:

1. **Record the stratum.** Today a certificate found in pass k is proved in a pass that
   reflects only the functions certified in passes before k. Store, per certified span, the
   pass that proved it (1 for forgepm's ten bastion functions, since two passes are enough
   there).
2. **Seed all, withhold per site.** A later build seeds every recorded certificate before its
   first pass, so the encoder reflects the same functions as the last pass of the old scheme.
   When the walk discharges a metric site of a seeded function of stratum k, the query leaves
   out the equations of every seeded function of stratum k or later (their symbols stay
   declared, uninterpreted). That is the obligation the old pass k proved: same goal, the
   same or a larger set of earlier equations.
3. **Fall back on any miss.** If a seeded function's metric sites do not all prove under
   that rule, drop every seed, discard the pass's diagnostics and run the passes as today.
   A seed is then only a hint about which functions to try: nothing is accepted that was not
   proved in this build.
4. **The key** only decides whether the hint is worth trying, so it can be coarse: the span
   and the source text of the function. A stale or wrong hint costs one wasted pass and
   changes no verdict.

What it needs: a per-query set of withheld symbols in `Refine_encode.query_instance_preamble`
and in the stage-2 unfolding (`Refine_reflect.unfold`), keyed on the metric site's owner; the
store (beside the VC cache, in `<cwd>/.march/cas`); and the argument that every OTHER
diagnostic of the seeded pass equals the old last pass's. That last part is the risk: the old
last pass discharges metric sites with every equation present, the seeded pass with some
withheld, so the VC text of those sites differs and a hint or a counterexample attached to one
could differ. `--hot-reload` slot hashes (`used_logic_hash_of_name`) read which equations a
proof unfolded, so the metric sites' frontier must be recorded as the old last pass would.

Recommendation: worth doing if 2.5 s of a 6.75 s stage matters more than the size of the
change (it touches the discharge path, which every query goes through). It needs the refine
oracle run with the store warm and cold, and a RED control for rule 2 (a function whose metric
proof needs its own equation must fall back, not pass).

A smaller step with no trust question: the first pass only has to decide the certificates, so
its final walk could stop after the last declaration that holds a metric site (it walks every
declaration up to there anyway, rule 2 of
`specs/progress/2026-11-29-refine-skip-stdlib-bodies.md`). Measured upper bound: the first
pass's final walk is 0.8 s, and bastion sits in the middle of the dependencies, so about half
of that. It changes what a cold second pass finds in the VC cache (see the other todo), so it
needs the cold-against-warm comparison.
