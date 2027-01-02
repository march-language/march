`[P2]` A function that passes named functions on is reflected (2027-01-01)

Item 1 of `specs/todos/2026-12-30-lemmas-over-functions-limits.md`, the part about a function's
own body.

## What changed

`fn merge(a, b) do Map.merge_with(a, b, Math.max_of, Map.str_cmp) end` was not reflected: it
calls a function that is defined only "for any function" (R6), and it names functions as values
(R7). So no theorem could mention `VectorClock.merge` or a CRDT merge.

`lib/refinecheck/refine_reflect.ml`, after the two fixpoints (reflected, and defined for any
function), one more pass that only adds. A function comes in when:

- it is a top-level function, not a lemma, not recursive;
- its only events are "names X as a value" for names passed at the calls below;
- every dependency that fails is a call of a function defined for any function, where each
  function argument is a name (no lambda, no local value) that stands for a reflected,
  monomorphic function: the function itself, or the one a curried wrapper calls (`value_form`,
  the rule of `specs/progress/2027-01-01-named-function-values.md`).

Such a call gets the callee's ordinary symbol, with the constant of each named function as
argument. It is not a "definition only" site: what the callee is given is pure, so two such
calls are equal where the program runs too. A function that was kept out only by a call of one
of these comes in on a later round.

Naming is an edge of the call graph (`Refine_term`, kind `Reference`), so a function that names
itself is recursive and stays out; the pass gives no termination certificate.

Nothing else is new: the same constant, the same ground equations, no axiom.

## Checks

- `test/test_refine_fn_lemma.ml`, group `reflect-fn-lemma`, "a function that passes named,
  reflected functions on is reflected": reflected with a specialisable callee, with a callee
  that hands the function on, and a caller of such a function. Kept out, with the old reason
  in `--reflect-report`: a name whose function has an effect (R6), a polymorphic one (R6), a
  lambda (R7), a name chosen by an `if` (R7), a function that names itself (R2). Three true
  theorems prove and five are not admitted, two of them refuted with a counterexample. In a
  program, a precondition that follows from the definition proves, and one that does not is
  not proved.
- `--check` time, compiler before and after, three runs each, alternating, on a machine that
  was running other jobs (seconds): trivial program 5.85 and 5.80; a program that builds a
  Map 8.70 and 8.64; a program with `derive Hash` 6.17 and 5.96. No difference above the
  noise. The idle-machine numbers and the list of stdlib functions that become reflected are
  in `specs/progress/2027-01-01-vector-clock-crdt-merge-laws.md`.
