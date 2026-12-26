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

A smaller step with no trust question: the first pass only has to decide the certificates, so
its final walk could stop after the last declaration that holds a metric site (it walks every
declaration up to there anyway, rule 2 of
`specs/progress/2026-11-29-refine-skip-stdlib-bodies.md`). Measured upper bound: the first
pass's final walk is 0.8 s, and bastion sits in the middle of the dependencies, so about half
of that. It changes what a cold second pass finds in the VC cache (see the other todo), so it
needs the cold-against-warm comparison.
