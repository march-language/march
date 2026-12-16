# Refinement probe queries declare a z3 constant named `_`

Logged 2026-11-09 (found while timing stage B of the Map/Set proofs, #1211).

Checking a trivial program with the stdlib's Set proofs in place starts two
`z3 -in` processes even when every verdict is cached. Each sends six
validity/satisfiability probes (`(assert (not P))` and `(assert (not (not P)))`)
over a return refinement that mentions `elts`, and each declares the
refinement's binder verbatim:

```
(declare-const _ M_List)
(assert (not (= ($elts$M_List _) ((as const MSet$Elem) false))))
(check-sat)
```

z3 rejects `_` ("invalid constant declaration, symbol expected"; "unknown
constant _"), then answers `sat` for the unconstrained remainder. Every probe
reads as satisfiable whatever the predicate, so whatever pass runs them never
fires on these refinements, and the queries are not served from the verdict
cache.

To do: find the probe (a vacuity/tautology check on `{T | P(_)}` that encodes
the binder without renaming it, as the obligation encoder does), rename `_` to
a fresh symbol, and add a test whose predicate is a tautology so the probe's
verdict is visible. Capture the traffic with a `z3` wrapper on `PATH` that tees
stdin when it is called with `-in`.

## Closed 2026-12-16: no longer reproduces

Checked on main at `e591fe34` with a `z3` wrapper on `PATH` that tees the `-in` traffic,
and with `MARCH_REFINE_Z3_LOG`:

- A trivial program starts no `z3` process at all now.
- Programs with return and parameter refinements over `elts(_)` (lists, `Set.to_list`,
  a user `Set(String)` measure) send the same pair of queries (`(assert (not P))`, then
  `(assert (not (not P)))`: they are the call-site check's "is it proved" and "is it
  violated" questions, not a separate probe), and the binder is `$self` in every one.
  No query declares `_`, and z3 rejects none.
- The suite's `z3-well-formed` group ("no query in this run was rejected by z3") already
  fails on any rejected query in the in-process tests.

Which commit fixed it was not searched for. Pinned by `underscore_binder` in
`test/test_refine_lemma.ml`: a tautology proves, a falsehood is violated, and the z3 log
has no `(declare-const _ ` and no rejected query. This test was NOT seen failing, since
the bug could not be brought back.
