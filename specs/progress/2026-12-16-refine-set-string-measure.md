`[P3]` A `Set(String)` measure over a String constructor field proves nothing

Found 2026-11-09 while reflecting String fields
(`specs/progress/2026-11-09-reflect-records-with-string-fields.md`).

```march
mod SM do
  type Ent = Ent(String, Ent) | Done
  @[measure]
  fn names(e : Ent) : Set(String) do
    match e do
      Ent(s, rest) -> union(singleton(s), names(rest))
      Done -> empty()
    end
  end
  fn add(s : String, e : Ent) : {Ent | member(s, names(_))} do Ent(s, e) end
  fn need(e : {Ent | member("a", names(_))}) : Int do 0 end
  fn go() : Int do need(Ent("a", Done)) end
end
```

`add`'s postcondition is `unreflectable-subject` and `go`'s call
`solver-undecided`, on main before and after String fields got the `$Str`
sort. `set_ret_elem` gives a `Set(String)` measure the element sort `Elem`
while the field it collects is now `$Str`, so the arm's axiom is refused by its
sort check; the measure should be `Set($Str)`.

Done when both obligations above prove, with a wrong variant that stays
unproved.

## Fixed 2026-12-16

Three changes, each needed:

- `Refine_encode.set_ret_elem` gives a `Set(String)` measure the element sort `$Str`
  (it fell into the `Elem` default), so `arm_axiom`'s sort check accepts the arm.
- `Refine_call`'s `reflect_field` reflects a String constructor field: a literal becomes
  its `$strN` constant, a variable its `$Str` constant. Before, the `$Str` sort went to
  `reflect_dt` as if it were a datatype, which failed the whole constructor and left the
  subject an unconstrained `$self`. `Refine_resolve.reflect_scalar` takes the same
  literal hook (`?foreign_str_lit`) for a constructor reflected at its datatype sort.
- `Refine_encode.wellsorted` accepts a constructor term that carries a String payload as
  the argument of an application or of another constructor (it was a `sort-conflict`).

Result on the program above (with the bare `empty` spelling): `add` proved, `go` proved,
`need(Ent("b", Done))` violated, `need(Ent(s, Done))` for an unknown `s` undecided.
Test: `scalar_fields_set_measure` in `test/test_refine_lemma.ml` (seen failing without the fix).

Not changed, noted while here:

- The example above writes `empty()`. The call spelling is not predicate vocabulary in a
  measure body for any element type (the `Set(Int)` version of the same program is also
  `unreflectable-subject`); the stdlib writes the bare `empty`.
- A WRONG postcondition `fn add_bad(s : String, e : Ent) : {Ent | member(s, names(_))} do e end`
  is a `sort-conflict` skip, not a violation. Still unproved, so not unsound.
