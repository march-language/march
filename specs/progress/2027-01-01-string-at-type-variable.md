`[P2]` A `String` at a type-variable parameter in a predicate (2027-01-01)

Item 9 of `specs/todos/2026-12-30-lemmas-over-functions-limits.md`.

## The fault

`fn pick(x : k, y : k) : k`, and in a lemma `pick(s, t) == s` with `s, t : String`:
`skip unreflectable-predicate` (inside: `sort-conflict`). Worse, a lemma with a parameter of
type `k`, called with a `String`, gave its caller no fact and no warning: the fact was an
assumption, and assumptions that fail the sort guard are dropped.

The guard is `wellsorted` in `lib/refinecheck/refine_encode.ml`. `String` is a sort apart in
the logic, and z3 rejects a term that mixes it with `Int`, so the guard admits a string only
where a reflected function's signature says `String`. A type variable in a signature was read
as "not a string".

## The change

`str_positions`: at one application, a type variable is a `String` position when every
parameter whose sort is exactly that variable has a `String` argument. The three walkers of
the guard (`mentions_str`, `str_term`, `wellsorted`) ask it where they asked `str_sorted`.
A result whose sort is such a variable is a `String` term.

A constructor term is a datatype value wherever it stands (`value` in `wellsorted`): as a side
of `=` or `!=`, and as the argument of a reflected function at a datatype or type-variable
parameter. The guard already accepted a `String` constant in a constructor field when the
term was the argument of a measure; now it does for `first_key(Cons((s, n), rest)) == Some(s)`
too, and a field may hold a `String` term, not only a constant. Without this no fact about a
list of pairs with `String` keys, or an `Option(String)`, reached the solver. A constructor
term is still refused at an `Int` parameter and against a `String`.

Not covered: the result of a polymorphic projection (`fn key(p : (k, v)) : k`) is not read as
a `String`, because the guard has no sort for the pair. A fact that compares it with a
`String` is dropped. The projection written at `String` works.

No other code changed. The instance pass that runs after the guard already gives the
application the symbol of the function at that sort (`pick@Str`), the same symbol a reflected
body that calls `pick` on strings uses; checked by reading the solver's input for a theorem
and a body with the same call. The symbol's only meaning is the function's own equation at
that sort, so nothing is assumed that the body path does not already state.

## Checks

- `test/test_refine_fn_lemma.ml`, group `reflect-fn-lemma`:
  - the guard on hand-built terms (a program cannot write the refused ones, the typechecker
    stops them first). Accepted: `pick(s, t) == s`, nested, `two(s, n) == s`. Refused: `Int`
    and `String` at one variable, a `String` at an `Int` or datatype parameter, the result
    read at the other variable's sort (`two(s, n) == n`), a `String` result used as an `Int`,
    a constructor term at an `Int` parameter or against a `String`, a constructor field with
    mixed sorts. Accepted: `opt(s) == Some(s)`, `len(Some(s)) == n`;
  - source cases: `pick(a, b) == a`, the same call in a theorem and in a body are equal, a
    curried comparator at `String`, an inductive lemma for every `k` called with a `String`
    (now gives the fact); the same theorem without the call stays unproved; a `String` in an
    `Option` and in a list of pairs; five false theorems are not admitted.
- Refine oracle (`scripts/refine-oracle.sh`), the compiler before this change against the
  compiler after it, same stdlib, 737 fixtures: `REFINEMENT DIAGNOSTICS IDENTICAL (15289
  lines)`. No row changed its verdict, in either direction.
- `scripts/gen-lemma-manifest.sh --check` with the compiler after the change: fresh (the same
  4031 stdlib lemmas prove, no new one).
