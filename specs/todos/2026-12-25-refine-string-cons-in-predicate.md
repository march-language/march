# A `Cons` or `Some` of a String cannot be written in a predicate

**Filed:** 2026-12-25, with `specs/progress/2026-12-25-stdlib-authority-laws.md`.

A predicate that applies a polymorphic stdlib constructor to a `String` is skipped as
`unreflectable-predicate`:

```march
pfn hs(l : List(String), x : String) : Bool do
  match l do
  Nil -> false
  Cons(y, rest) -> y == x || hs(rest, x)
  end
end

@[lemma]
pfn head_found(x : String, t : List(String)) : {Unit | hs(Cons(x, t), x)} do () end   -- skipped
```

The same holds for `Cons("a", t)`, a list literal of strings (`["get", "head"]`) and `Some(x)`
with `x : String`. It also holds in an `assert` inside a proof, which is where it hurts most:
an inductive proof over `List(String)` cannot name `Cons(x, acc)` in a step.

What works, for comparison: `Cons(x, t)` with `x : Int` or `x : Bool`; a constructor of a
type the program declares with a `String` field (`Box(x)`); a list of strings passed as a
variable.

**Workaround in use.** A one-line wrapper function is read correctly, so `stdlib/authority.march`
declares two proof-only ones and writes every such term through them:

```march
ghost pfn cons_text(x : String, t : List(String)) : List(String) do Cons(x, t) end
ghost pfn some_text(x : String) : Option(String) do Some(x) end
```

and lifts the list literal of HTTP methods into `pfn scope_methods()`. When the encoding is
fixed, remove both ghost functions and write `Cons` and `Some` directly.

**A second shape, seen once.** `assert hs(l, x) == (y == x || hs(t, x))` (a `Bool` equation whose
right side holds a `String` comparison) is also `unreflectable-predicate`. The proofs did not
need it, so it was not investigated further.
