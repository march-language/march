# The postcondition gate rescanned every contract on every round

Every compile checks the stdlib's own contracts, so the cost of the gate grows with the
stdlib. After the stdlib lemma expansion (PR #1639), a warm `march --check` of a small
program took about 5.5 s of CPU, up from about 2.0 s. The extra time was OCaml work in
the refinement stage, not z3.

Stack samples put about 40% of the run in `Refine_post.gate_unverified_posts_ih`:

- `calls_pending` rebuilt the list of pending names for every item, and `eligible` and
  `calls_pending` walked the item's body again on every round. Both then searched lists.
- The lemma pass at the end of `Refine_check.check_module_pass` scanned all of `defs`,
  `lemmas_q` and `lemma_call_sites` once per lemma.

Now each body is walked once, the names are looked up in hash tables, and the three scans
use indexes built once. Hash keys only narrow the candidates: physical equality still
decides, as before.

Result: about 3.75 s for the same check. The `--refine-report-sites=all` output of eight
programs (25,725 lines) is identical before and after.

The rest of the increase has no single hot spot in the samples.

`strength_deterministic` (`test/test_refine_law_coverage.ml`) compared two runs that each
stop after 5 s of wall clock, so it failed on a loaded machine. It now sets
`MARCH_LAW_STRENGTH_MS` high enough that the clock does not cut either run short.
