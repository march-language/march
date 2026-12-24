# Reflection of Int loops and of nested loop helpers

**Done:** 2026-12-24.

Two shapes of loop kept a function out of the refinement logic. Both are now reflected with no
annotation.

## Int recursion (rule R2)

A recursive function whose recursion is not structural needed a written `@[decreases]`. The
checker now runs the metric search of `--refine-infer` (`Refine_check.infer_metrics`, the
candidates of `Refine_term.candidates`) during a plain `--check`, for the cycles a proof needs:

- `Refine_reflect.install` runs `analyze` once more, taking every unproved, unannotated recursive
  unit as certified. A unit reflected in that run and blocked on R2 in the real one is recorded
  in `Refine_reflect.termination_wanted`: a metric is the only thing it lacks.
- `Refine_check.check_module_pass` picks the targets. The roots are the predicate call sites in
  the program's own files, the lemmas in those files, and every lemma those files call. A wanted
  unit reachable from a root is searched. When `--emit-lemma-manifest` writes the manifest, every
  stdlib lemma is a root, because that run proves them all.
- A metric that proves marks the unit `metric` in `Refine_term.last_certs` and is kept in
  `Refine_check.reflect_metrics`. The existing late-certificate loop then seeds it and checks the
  module again.

A recursive lemma in the program's own files that fails L4 (no termination proof for its
induction) is searched too. The induction gate (`ih_prepare`) plans the metric found through
`Refine_term.plan_metrics ~override` exactly as it plans a written `@[decreases]`, and the module
is checked once more (`reflect_rerun`).

Nothing is trusted: a metric is accepted only when every recursive call of the cycle proves that
it decreases and stays non-negative.

## Nested helpers that capture (rule R1)

A local `fn` that read a variable of the enclosing function was `R1:captures`. It is now
reflected when the captures are plain parameters of the enclosing function:

- the helper is one of the `fn`s the body of a one-clause, unguarded, top-level function opens
  with, and that function has no refined parameter;
- each capture is a simple parameter of that function, of type `Int`, `Bool`, `String` or a list
  of those, and the helper does not rebind it;
- every site that targets the helper is a call that sees the same binder.

The helper's logic symbol takes the captures as extra parameters (`Refine_reflect.fn_captures`),
and each call site passes them through `Reflect_state.site_args`, the mechanism lambda
specialisations already use. `Refine_term.capture_params` lets a metric name a capture, so
`go(i)` with the bound `n` captured gets `n - i`. `with fuel(f, N)` now also covers `f/helper`.

## Tests

`test/test_refine_loops.ml` (group `reflect-loops`, 11 cases): reflection without annotation,
inductive laws that prove and false ones that do not, capture argument order, shapes outside the
rule keeping their blocker, three non-terminating lemmas that must stay invalid, the demand rule,
and the two switches (`MARCH_REFLECT_INFER=0`, `MARCH_REFLECT_PERTURB=no-captures`) as RED
controls.

## Docs

`specs/lang/refinement-types.md`: "Loops the checker certifies by itself", R1, R2, "Inferring a
metric". `specs/lang/lemmas.md`: the termination rows.

Open limits: `specs/todos/2026-12-24-refine-loop-reflection-limits.md`.
