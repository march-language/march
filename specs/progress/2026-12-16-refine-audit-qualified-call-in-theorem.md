# Coverage audit: a lemma whose theorem calls another module is no longer "unenforced"

Item 6 of `specs/todos/2026-11-15-refine-checker-gaps-from-stdlib-laws.md`.

```march
@[lemma]
fn cdiv_is_some(a : Int, b : Int) : {Unit | Option.is_some(cdiv(a, b)) == (b != 0)} do () end
```

is proved, but `--refine-audit` said "return of `cdiv_is_some`: `<predicate> == (b != 0)`:
this refinement was declared here, but no occurrence with the same enclosing name and
predicate text survives desugaring", so `audit-baseline`'s `corpus_unenforced_ceiling = 0`
would fail for a stdlib law of this shape.

Cause: `Refine_audit.desugar_dropped` matches a refinement before and after desugaring by
its `Refine_scope.pred_str` text. Before desugaring a qualified call is
`EApp (EField (ECon "Option", "is_some"), …)`, which `pred_str` had no arm for
(`<predicate>`); after, the head is the flattened `EVar "Option.is_some"`, which prints by
name. The texts differed, so the site counted as dropped.

Fix: `pred_str` renders an application whose head is a module path (`qualified_head`)
as `M.N.f(args)`, the same text as the desugared copy.

Tests (`test/test_refinecheck.ml`, group `audit-classify`, both seen failing without the
fix): the audit drops no site for the program above; `pred_str` of the raw `A.B.f(x)`.

Not done: the six laws the 2026-11-15 laws pass dropped for this reason
(`Math.checked_div_is_some` and five others) are not re-added here.
