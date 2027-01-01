`[P1]` `CRDT.LWWRegister.merge` does not commute for two writes its order ties (2027-01-01)

Found while proving the merge laws (`specs/progress/2027-01-01-lww-register-laws.md`).
`merge(a, b)` keeps `b` when `b` is later than `a` in the order (clock sum, clock key, `to_string`
of the value), and `a` otherwise. When the three agree on two DIFFERENT registers, `merge(a, b)`
is `a` and `merge(b, a)` is `b` (`LWWRegister.merge_by_tied` proves exactly this). The doc comment
of `merge` says "`merge(a, b)` and `merge(b, a)` are the same register"; that is false in both
cases below. Both run the same interpreted and compiled, and with the standard library as it was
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

## 2. Two different clocks with the same sum and the same key: the clocks differ

`clock_key` joins `actor:count` with commas and does not escape the actor name, so an actor
named `p:1,q` with count 2 prints as the two actors `p` with 1 and `q` with 2.

```march
let ca = VectorClock.advance(VectorClock.advance(VectorClock.advance(VectorClock.new(), "p:1,q", 2), "r", 1), "s", 1)
let cb = VectorClock.advance(VectorClock.advance(VectorClock.advance(VectorClock.new(), "p", 1), "q", 2), "r:1,s", 1)
-- VectorClock.compare(ca, cb)     Concurrent
-- sums                             4 and 4; both keys are "p:1,q:2,r:1,s:1"
let ra = CRDT.LWWRegister.new("same", ca)
let rb = CRDT.LWWRegister.new("same", cb)
CRDT.LWWRegister.equal(CRDT.LWWRegister.merge(ra, rb), CRDT.LWWRegister.merge(rb, ra))
-- false: merge(ra, rb) keeps ca and merge(rb, ra) keeps cb
```

`get` agrees here (the values are the same string), so this one needs actor names that contain
`:` and `,` and shows only in `clock` and `equal`.

## What a fix needs

- For 2: a key that is one-to-one on clocks. Compare the sorted entry lists themselves
  (actor by actor, then count) instead of one joined string, or escape the actor names.
- For 1: an order on the values that is total on values, not on their text. `merge` takes any
  type, so that is either an `Ord` constraint on `T(a)`'s operations (an API change) or a
  documented requirement that `to_string` is one-to-one, with `merge_by` for the types where it
  is not (a caller can pass its own `text`).
- The laws are already stated so that a fix shows up as a stronger theorem: once ties imply
  equal registers, `merge_by_commutes` loses its condition.

Not fixed here: both fixes change what `merge` returns for inputs that exist in the wild, and
the second is an API decision.
