`[P3]` Some stdlib calls are never translated as a call's subject, so a lemma about them cannot help.

Found 2026-11-04 building stdlib lemma sweep S1 (`specs/2026-11-04-stdlib-lemma-sweep-design.md`
§2.1). Each lemma below proves, but a caller's precondition over the call stays
`unreflectable-subject` ("the argument … could not be translated to SMT, so no goal was built")
whether or not the lemma is called first:

```march
fn need_eq(a : Int, b : {Int | _ == a}) : Int do 0 end
fn need_b(a : Bool, b : {Bool | _ == a}) : Int do 0 end
fn need_oeq(a : Option(Int), b : {Option(Int) | _ == a}) : Int do 0 end

need_eq(x, Option.unwrap_or(Some(x), d))         -- let-bound, the same call proves
let a = Option.is_some(o)                        -- also Result.is_ok / is_err
let b = Option.is_none(o)
need_b(a, !b)
let h = List.head_opt(Cons(x, xs))
need_oeq(Some(x), h)
```

By contrast `Result.to_option(Option.to_result(o, e))` (an `Option` subject) and a `let`-bound
`Result.unwrap_or(Ok(x), d)` prove by unfolding. So it is not "every `Option`" or "every
polymorphic call": find which shapes the subject translator refuses (a direct polymorphic
argument; a `Bool` from a `match`; `head_opt`'s `Cons(h, _)` pattern?).

Done when each call above is translated as a subject, and the `Option` / `Result` lemmas of
the sweep design's §2.1 (`unwrap_or`, `is_some` / `is_none`, `is_ok` / `is_err`, `head_opt`)
ship with `reflect-stdlib-sweep` cases.


## Fixed (2026-12-14)

Cause: `Refine_resolve.reflect_scalar`, which turns a call argument into an
SMT term, had no arm for a Boolean connective or for a constructor. `!b` is
`not(b)`, so it went to the named-call arm, found no postcondition for `not`
and fell back to `plain`, whose variable resolver is always None: any
argument naming a variable failed. A constructor argument (`Some(x)`) fell
straight to `plain` the same way. The direct-call form
`Option.unwrap_or(Some(x), d)` failed for the same reason: stage 2 reflects
the call's own arguments through `reflect_scalar`, and its `Some(x)` failed.

Fix (`lib/refinecheck/refine_resolve.ml`):
- `not`, `&&`, `||` at `SBool`: reflect the operands at `SBool` and combine,
  placed before the named-call arm.
- A constructor at a datatype sort whose datatype declares it: the
  constructor term over its fields, each reflected at its field sort
  (`ctor_field_sorts_poly` instantiated at the sort's arguments, as
  `Refine_call.reflect_dt` already does).
Either arm falls back to `plain` when an operand does not reflect, so a
failure is the old skip, never a partial term.

Not covered: a constructor argument at an `Option` parameter in a query with
no reflected call stays a skip (stage 1 reads the parameter at `Int`).

The stdlib lemmas the todo suggested are not needed: every call above
proves by unfolding alone.

Tests: `test/test_refine_stdlib_sweep.ml` `subjects` (group
`reflect-stdlib-sweep`): the four calls from the todo, `!Result.is_err(r)`,
`!b` over plain Bool parameters, and the false variants (`need_b(a, b)` with
`b = is_none(o)` and `Some(x + 1)` against `head_opt(Cons(x, xs))` are now
reported violated; `need_b(a, a && b)` is not proved).
