`[P1]` The laws of `CRDT.LWWRegister.merge`, and two cases where it does not commute (2027-01-01)

Part C of the CRDT laws.

## Findings: `merge(a, b)` and `merge(b, a)` can differ

Both are in `specs/progress/2027-01-01-lww-register-ties.md` with their programs. Both run the
same interpreted and compiled, and with the standard library as it was before this work.

1. **Two values with the same `to_string`.** `0.1 + 0.2` and `0.3` are different `Float`s that
   both print `0.3`. Two registers made with `new` at the same clock holding them:
   `get(merge(a, b)) == get(merge(b, a))` is `false`. Two replicas that merge in opposite
   orders read different values from then on.
2. **Two clocks with the same sum and the same printed key.** The key joins `actor:count` with
   commas and does not escape the actor name. `{"p:1,q": 2, "r": 1, "s": 1}` and
   `{"p": 1, "q": 2, "r:1,s": 1}` are concurrent, both sum to 4 and both print
   `p:1,q:2,r:1,s:1`. With the same value, `equal(merge(a, b), merge(b, a))` is `false`: each
   order keeps its first argument's clock.

The doc comment of `merge` said "`merge(a, b)` and `merge(b, a)` are the same register". It
now says when. Neither case is fixed here: a fix changes what `merge` returns, and the first
one needs an order on values (an API decision).

## What is proved

No `@[trusted]`, no new `@[assume]`, no admitted lemma, no checker change.

`merge` compares by `VectorClock.sum`, a sort of the clock's entries and `to_string`, none of
which the checker reads (a fold and a sort with lambdas, an interface dispatch). The decision
is now a function of its own that takes the three as arguments:

    later_by(a, b, weigh, key, text)     -- a is later than b
    merge_by(a, b, weigh, key, text)     -- if later_by(b, a, ..) do b else a end
    merge(a, b) = merge_by(a, b, VectorClock.sum, clock_key, text_of)

and the laws are proved of `merge_by` for EVERY `weigh`, `key` and `text`, so they hold of
`merge` whatever those three compute (`stdlib/crdt.march`, 12 lemmas):

- `later_asymmetric`, `later_transitive`, `later_or_tied` (two writes are tied, `tied_by`,
  exactly when neither is later), `tied_same_rank`.
- `merge_by_picks`, `merge_by_idempotent` (`merge_by(a, a) == a`), `merge_by_associative`
  (equality of registers, no condition).
- `merge_by_commutes`: `merge_by(a, b) == merge_by(b, a)` unless `a` and `b` are tied.
  `merge_by_tied`: when they are, `merge_by(a, b) == a` and `merge_by(b, a) == b`.
  `merge_by_commutes_in_text`: the two orders always give a value with the same `text`.
- `set_wins`: for a register whose clock is well formed, `merge_by` of it and a `set` on top of
  it is the `set`, in either order (with `VectorClock.sum`, any `key` and `text`).
- `merge_is_merge_by` (symbolic): `merge(a, b)` is that call of `merge_by`.

`VectorClock` (4 lemmas): `sum_is_total`, `sum_of_new`, `sum_after_increment` (`sum + 1`).

So: associative and idempotent always; commutative exactly when the order separates the two
writes. Finding 1 is a tie in `text` between different values, finding 2 a tie in `key`
between different clocks.

## What is not proved (bounded)

- Nothing about `clock_key` or `to_string` themselves: when two different registers tie is
  not characterised beyond the two cases found.
- "A causally later write wins" for two arbitrary clocks (`happens_before(ca, cb)` gives
  `sum(ca) < sum(cb)`): `VectorClock.compare` is a fold with a lambda over `keys`, not read.
  `set_wins` is the case of one write on top of another.
- `LWWRegister.equal`.

## Runtime changes

- `LWWRegister.merge` calls `merge_by(a, b, VectorClock.sum, clock_key, text_of)`; the private
  `later` is replaced by the public `later_by` and `merge_by`, which call the three functions
  they are handed, in the same order and as lazily as before (the key only when the sums are
  equal, the text only when the keys are).
- `VectorClock.sum` passes `Map.add_value` to `Map.fold` where it passed a lambda.

## Checks

On the tree of this commit. z3 4.16.0.

- `--check --stdlib-source` of each module as the entry: `crdt` 86 rows proved (75 before),
  `vector_clock` 47 (42), `map` 781, `hamt` 288, `unrestricted_laws` 611, `general_laws` 880,
  `value_laws` 1051; none violated, no new skip. (`UnrestrictedLaws.clock_sum`, a symbolic law
  that spelled out the lambda `sum` passed to `Map.fold`, stopped proving when `sum` took the
  named step; it names `Map.add_value` now.)
- `stdlib/lemmas.verified`: 4333 lemmas, fresh (16 new, and `later_wins` gives way to
  `merge_is_merge_by`).
- The two findings, each run interpreted and compiled, with the stdlib before this work and
  with this one: same output (the probe is in the todo).
- False variants are rejected: `merge_by(a, b) == merge_by(b, a)` with no condition, and
  `merge_by(a, b) == a`, are not proved.
- Planted bugs (`reflect-stdlib-list`), 8 new cases, all pass: an order in which the smaller
  sum is later (`set_wins`); a tie-break that is not strict (`later_asymmetric`,
  `later_or_tied`, `merge_by_tied`; `merge_by_commutes` stays true under it, which a first
  version of the test got wrong); two keys that each count as later (`later_asymmetric`,
  `later_transitive`, `merge_by_commutes`, `merge_by_associative`); a merge that keeps the
  earlier write; a `merge` that swaps its arguments; a `sum` that starts at one; an increment
  that counts down (`sum_after_increment`, `set_wins`).
- `pred-names` 33 of 33.
- Behaviour: every probe prints the same with the old and the new stdlib, interpreted and
  compiled. Benchmark of 150,000 `set`/`merge`/`get` (`--opt 2`, six alternating runs): 0.41 s
  before (0.35 to 0.46), 0.44 s after (0.36 to 0.48), on a loaded machine. Leak check of the
  register probe: 1 object live at exit before and after (a string from `println`).

Not run with this commit: the audit baseline (regenerated in the last commit of the series),
the ordinary suites and the full refinement suite (run on the last tree).
