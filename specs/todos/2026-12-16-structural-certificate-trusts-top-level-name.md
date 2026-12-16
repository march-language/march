`[P2]` The structural certificate trusts a top-level value spelled like a pattern component

Found 2026-12-16 while fixing the lemma `let` quirks
(`specs/progress/2026-12-16-lemma-checker-let-quirks.md`). Unsound: a function that loops
is certified.

```march
mod M do
  type G = ZMsg(Int, G) | ZEnd
  let k = ZEnd
  fn f(g : G) : Int do
    match g do
      ZMsg(_, k) -> f(k)
      ZEnd -> f(k)        -- this `k` is the top-level one
    end
  end
  fn main() : Int do f(ZEnd) end
end
```

`march --check --termination-report` says `term A structural … f … cert=structural`, and
`f(ZEnd)` calls `f(ZEnd)` for ever.

Cause: `Refine_encode.structural_subvars` returns a set of NAMES. `k` is bound once in the
body, structurally, so it is in the set; `Refine_term.certify`'s `edge_ok` then accepts any
call argument spelled `k`, also in the arm where no local `k` is in scope and the name is
the module's. The set's own rule ("every binder of the name in the body must be
structural") counts binders in the body only. The same by-name test serves the induction
hypothesis and the measure gate, so a lemma of this shape would be admitted too.

Not run on a build of the base commit; by reading, the by-name path is unchanged since
before 2026-12-16 (that day's change only added a second, scope-aware accept path).

Fix direction: `Refine_encode.structural_arg_occurrences` (added 2026-12-16) already
answers per occurrence, by lexical scope, and says no here. Make it the only rule in
`edge_ok` and move the other consumers of the by-name set to it; or, as a smaller step,
have the by-name set drop a name that is used where no binder of it is in scope.

Done when the program above is `unproved`, with a test.
