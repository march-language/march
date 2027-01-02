`CRDT.LWWRegister.merge` does not commute for two writes its order ties: closed (2027-01-01)

Closed the same day. Case 2 is fixed (the clock key is one-to-one). Case 1 is decided: option E
below, chosen by the user. `merge` is unchanged and its doc states the condition; the new
`merge_ord` breaks the tie on `compare`. What was done and what is not proved is at the end.

Found while proving the merge laws (`specs/progress/2027-01-01-lww-register-laws.md`).
`merge(a, b)` keeps `b` when `b` is later than `a` in the order (clock sum, clock key, `to_string`
of the value), and `a` otherwise. When the three agree on two DIFFERENT registers, `merge(a, b)`
is `a` and `merge(b, a)` is `b` (`LWWRegister.merge_by_tied` proves exactly this). The doc comment
of `merge` says "`merge(a, b)` and `merge(b, a)` are the same register"; that is false in case 1
below (and was false in case 2). Both ran the same interpreted and compiled, and with the standard library as it was
before the laws were written.

## 1. Two values with the same `to_string`: `get` differs

`to_string` of a `Float` does not print every digit, so two different floats can print alike.

```march
let x = 0.1 + 0.2                                  -- 0.30000000000000004
let y = 0.3
let fa = CRDT.LWWRegister.new(x, VectorClock.new())
let fb = CRDT.LWWRegister.new(y, VectorClock.new())
-- x == y                                            false
-- to_string(x), to_string(y)                        "0.3", "0.3"
CRDT.LWWRegister.get(CRDT.LWWRegister.merge(fa, fb)) == CRDT.LWWRegister.get(CRDT.LWWRegister.merge(fb, fa))
-- false: two replicas that merge in opposite orders read different values, for good
```

The same holds of any value type whose `to_string` is not one-to-one. The two writes must
also tie in clock sum and clock key: two registers made with `new` at the same clock (as here),
or two replicas that wrote under the same actor name. Two `set`s by different actors on top of
one register do not tie (their keys differ).

## 2. Two different clocks with the same key: FIXED

The clock key did not escape actor names, so two different clocks could print as one key and
`equal(merge(ra, rb), merge(rb, ra))` was false. Fixed on 2027-01-01
(`specs/progress/2027-01-01-lww-clock-key-one-to-one.md`). Case 1 is what stays open.

## The options for case 1

After the fix of case 2, two registers tie only when their clocks have the same count for
every actor AND their values print alike. Two different values at one clock come from two
`new` at the same clock, or from two replicas that write under one actor name; two `set`s by
different actors never tie.

| Option | What it takes | What it breaks |
|---|---|---|
| A. `merge` requires `Ord` of the value and ties break on `compare` | a constraint on `merge` (and on what calls it) | every caller whose value type has no `Ord`: records and user types need `derive Ord`; an API change. `Float` has `Ord`, so the example above is fixed |
| B. a structural order on any type | nothing in the API | there is none to use. `x < y` at a type variable typechecks with no constraint, but at a user type with no `Ord` the interpreter stops with "no `Ord` implementation for this type" and a compiled program answers `false` (they disagree; probe: `type C = A \| B(Int)`, `lt(B(1), A)` through `fn lt(x : a, y : a) do x < y end`). So this would need a new builtin first |
| C. tie-break on a hash | `hash` is the `Hash` interface, so the same constraint as A | same callers as A, and two values with one hash still tie, so the law keeps its condition |
| D. document it: the values of one register must print differently, and `merge_by` takes the caller's own `text` for a type where they do not | a doc change only (the doc of `merge` already says so since the laws landed) | nothing; the law keeps its condition `tied_by` |
| E. D, plus a new `merge_ord(a, b)` with `Ord`, proved commutative with no condition | one new function, `merge` untouched | nothing; callers choose |

Recommendation: E. `merge` keeps working for every type and every existing caller, the new
function gives a merge that converges with no condition for the types that can be ordered, and
the condition on `merge` is stated in its doc and in `merge_by_commutes`. A is the cleanest
end state but breaks callers; it can follow E after a deprecation. The disagreement between
the interpreter and compiled code under B is a separate bug and is not filed here.

## What was done for case 1 (option E)

- `merge`'s doc says: the values of one register must print differently for `merge` to
  converge; otherwise use `merge_ord` or `merge_by`.
- `LWWRegister.merge_ord(a, b)`, for a value type with `Ord`: `merge` with the last step
  replaced by `compare(va, vb) > 0`. With it are `later_ord_by` and `merge_ord_by(a, b, weigh,
  key, above)`, the same merge for any ranking of the clocks and any `above`.
- Proved, for every `weigh`, `key` and `above`:
  - `merge_ord_by_commutes_in_get`: `get(merge_ord_by(a, b, ..)) == get(merge_ord_by(b, a, ..))`
    when `above` orders the two values (at most one is above the other, and two values with
    neither above are equal). No condition on the clocks and none on how the values print.
  - `merge_ord_by_commutes_in_clock`: the two orders keep clocks with the same `key` and the
    same `weigh`, with no condition at all.
  - `merge_ord_by_idempotent`, `merge_ord_by_picks`.
- Planted bugs (`test/test_refine_stdlib_list.ml`): a key step where both count as later, a
  merge that keeps the earlier write, a merge that resets the clock it keeps.
- Run: `0.1 + 0.2` against `0.3` at equal clocks reads different values through `merge` and the
  same value (the larger) through `merge_ord`, interpreted and compiled
  (`test/stdlib/test_crdt.march` has the case).

## Not proved

- **`merge_ord(a, b) == merge_ord(b, a)` as registers.** The laws say the value, the clock's
  key and the clock's total agree. That two clocks with one key are the same clock is a fact
  about `clock_key` the checker cannot read (see the clock-key note), and the checker does not
  read equality of two maps.
- **That `compare` is an order.** The hypothesis of `merge_ord_by_commutes_in_get` is about
  `above`; that `compare(p, q) > 0` meets it is a property of each type's `Ord` impl (true of
  `Int`, `Float` without NaN, `String`; not checked for a user's impl).
- **That `merge_ord` is `merge_ord_by` with `compare`.** `merge_ord` passes a lambda, and the
  checker does not identify it with the same lambda written in a theorem ("solver-undecided").
  With a named helper in place of the lambda the theorem proves, but compiled code then fails
  to build: "ambiguous interface-method call to `compare`" (the `Ord` of the caller is not
  carried through a function passed by name). So the link is by reading the one-line body.
- **Associativity of `merge_ord_by`.** It needs `above` to be transitive over three values;
  not stated.
