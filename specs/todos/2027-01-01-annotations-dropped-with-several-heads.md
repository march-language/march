`[P1]` # Parameter annotations are ignored in a function with several heads or a value guard

**Filed:** 2027-01-01, found while writing `style/state-bounds`.

```march
fn wr(Nil, y : Int) : Int do 1 end
fn wr(Cons(x, r), y : Int) : Int do 2 end
fn g(x : Int, n : Int) : Int when n > 0 do 1 end

wr([], "s")      -- typechecks
g("x", 1)        -- typechecks
```

`desugar_fn_def` (`lib/desugar/desugar.ml`) merges the heads into one clause whose parameters have no
type unless the first head matches everything (`first_dominates`, `merged_param`). That is on purpose
for a refinement: the first head's predicate must not become the contract of the others. The base type
goes with it, and nothing else checks it.

A bound in brackets is lost the same way: in `fn multi[a : Eq](Nil, y : a)` the `a` of the bound is a
variable of its own, so a call at a type without `Eq` is accepted unless the body itself needs `Eq`.

**Fix idea.** Keep each annotation with its refinements stripped, where every head that annotates the
parameter gives the same base type, and report heads that disagree. Programs that pass today with a
wrong annotation will be refused: measure over the corpus first.
