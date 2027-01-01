`[P1]` `CRDT.LWWRegister.merge` does not commute for two writes its order ties (2027-01-01)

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

## What a fix needs

- An order on the values that is total on values, not on their text (options above).
- The laws are already stated so that a fix shows up as a stronger theorem: once ties imply
  equal registers, `merge_by_commutes` loses its condition.
