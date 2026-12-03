# ocap 8c: callers of a public function see its written capture scheme (2026-12-02)

Closes the todo filed during 8c-2 (logged 2026-12-01, `[P3]`): since 8c-2 a public function's
written signature bounds its body at every public position, but callers still instantiated
the scheme inferred from the body (plan `specs/plans/2026-11-29-ocap-p8c-public-signatures-plan.md`,
"Rulings for 8c-2"). A caller could see less than the signature says, and a body edit that
stayed inside the signature could change a caller's verdict.

## What changed

`lib/typecheck/capture.ml`:

- `scheme` gains `sc_call_bounds` / `sc_call_flows`: what a caller instantiates. `finish_inst`
  (the one place a scheme's bounds and flows are copied onto an instance: calls, a function
  used as a value, a top-level `let`, a spawned actor's handlers) reads them. The checks of the
  function's own body (rules 3 and 4, `capture_borrow_escape`) still read the inferred
  `sc_bounds` / `sc_flows`, so they keep comparing the body against the signature.
- `written_view g sc`, applied once per public function when its recursive group is
  generalised (only keys in `s.sigs`, so private functions, lets and lambdas are untouched):
  - each set at a written position (`written_positions` over the annotated parameters and the
    annotated result; a bare position is `()`) is classed as an input or an output by
    `polarities` (a function's parameter flips the side);
  - an output's bounds are its written scopes; it receives exactly the written inputs that
    share one of its written capture variables;
  - the function's value (`sc_val`, what running it runs) receives the written inputs whose
    variables the clause lists (`g_vars`);
  - inferred flows from unwritten positions (unannotated parameters, type variables) are kept,
    as are bounds and flows on unwritten positions, so the view is per position, not
    all-or-nothing;
  - a function with a different arity than its first clause's signature keeps the inferred
    scheme.

Since the checks already bound the inferred scheme by the written one, the call view only ever
adds to what a caller sees: a caller can now be rejected where it was accepted when the callee
did less than its signature says, never the reverse (except where the callee is itself already
in error).

Cost: one walk of the written types per public function per check, done at generalisation,
nothing per call site. No run-time effect (the pass emits no code).

## Tests

`test/test_captures.ml`, group "callers see the written scheme". Each of the first three runs
the caller against two callee bodies that both stay inside one signature and requires the same
rejection from both:

- a result written `(Int -> Int needs c)` carries the argument out: `apply(make(<println
  closure>), 1)` is `capture_into_pure` whether `make` returns `fn x -> x` or `fn x -> f(x)`;
- a result written `(Int -> Int needs IO.Console)` captures `IO.Console`, whatever the body
  returns;
- a clause `needs c` runs the argument: a public caller passing its own `needs d` parameter
  to it is `capture_unlisted_call` whether the body calls `f` or not;
- controls: an unwritten result keeps the inferred scheme, and a written type variable stays
  parametric (both clean).

Red on main (`origin/main` 7bb13f328): the three same-verdict cases fail (the body that does
less than its signature was accepted); the two controls pass.

Suites: `scripts/affected.sh --run --no-oracles` (all selected, `errors` and `refinecheck`
included), `captures` (183, with the stdlib sweep and the soundness oracle) and
`cap_conformance` (460) green. `scripts/oracle-base.sh types refine` against 7bb13f328: both IDENTICAL (types: core AST and
13,524 diagnostic lines over 1,102 fixtures; refine: 12,962 lines over 623 fixtures). No corpus
program has a public function whose body does less than its signature at a position a caller
observes; the stdlib sweep (`MARCH_CAPTURES=all`) is clean too, so no stdlib caller changed.

Note for whoever runs these: run them with a private `TMPDIR`. A `cap_ceiling` case writes its
input to `$TMPDIR` and the compiler walks the input's directory, which on a shared 32 GB
`$TMPDIR` sat for 25+ minutes (the same compile takes 2 s from a small directory).
