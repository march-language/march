`[P3]` # A bound in brackets on a later head of a function is ignored

**Filed:** 2027-01-01.

```march
fn multi(Nil, y : a) : Int do 1 end
fn multi[a : Eq](Cons(x, r), y : a) : Int do 2 end
```

`group_fn_clauses` (`lib/parser/parser.mly`, and `selfhost/parser.march`) keeps the `fn_bounds` of the
first head only, without a word. The return type and `needs` may stand on any one head.

**Fix idea.** Take the bounds of all heads together, in both parsers.
