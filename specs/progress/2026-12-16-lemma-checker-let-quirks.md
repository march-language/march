# Two `let` quirks in lemma bodies

From `specs/todos/2026-11-06-lemma-checker-let-quirks.md` (found writing Session.Theory C4).
The todo keeps only its diagnostics wish (a hint when a callee lemma is not admitted).

## 1. A `let` that reuses another arm's pattern variable broke the termination check

```march
@[lemma]
fn size_nonneg(g : G) : {Unit | size(g) >= 0} do
  match g do
    GMsg(f, k) -> size_nonneg(k)
    GChoice(a, b) ->
      let k = pick(a, b)      -- renaming this to `nxt` made the lemma valid
      size_nonneg(a)
      size_nonneg(b)
    GEnd -> ()
  end
end
```

was `invalid_lemma` (L4). Cause: the structural certificate asks
`Refine_encode.structural_subvars`, which trusts a component by NAME over the whole
body. To stay sound it drops any name that also has a non-structural binder anywhere,
so the `let k` distrusted the `GMsg` arm's `k`.

Fix: `Refine_encode.structural_arg_occurrences`, a scope-aware pass over the same binder
forms. It returns the bare-variable call arguments (each `EVar`'s name, compared
physically) whose referent, by lexical scoping, is a strict pattern component of the
parameter's entry value. `Refine_term.certify`'s `edge_ok` accepts an edge when the
by-name set has the argument, or when this very occurrence is in the scoped result. The
by-name set and its other consumers (the induction hypothesis, the measure gate) are
unchanged.

Still refused, as tests: recursing on the `let`-bound `k` in the other arm, and on a
component rebound by a `let` before the call.

## 2. An `assert` through a `let` bound to a constructor value did not prove

`let a = AMsg(f, t)` then `assert tr(LCons(t, k), f) == ACons(a, tr(k, f))` was
`reflect-fuel`; with `AMsg(f, t)` inline it proved. A `let` bound to a reflected call is
linked because `visit` records it in the launder table and stage 2
(`Refine_call.check_call`) turns the entry into the path fact `r == f(x)`. A constructor
right-hand side was not recorded.

Fix: `visit` records `let a = C(…)` when the value is a constructor over variables, Int
and Bool literals and such constructors (`Refine_scope.let_ctor_value`) and does not
mention `a`; stage 2 adds `a == C(…)` for it. The entry is retired by the same rule as
every launder entry (when `a` or a name the value mentions is rebound). No other consumer
of the table reads a constructor entry.

## Tests

`let_quirks` in `test/test_refine_lemma.ml` (group `reflect-lemma`): the two accepts above
(each seen failing without its fix) and three rejects (two L4 cases; a wrong constructor
in the `let` proves nothing).

## Noted, not changed

While writing the repro: a lemma whose theorem mentions types named with one capital
letter (`type A = …`, `type T = …`) was `unreflectable-predicate` where the same program
with longer type names proved. Not investigated.
