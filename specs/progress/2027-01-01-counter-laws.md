`[P1]` The laws of `GCounter` and `PNCounter` themselves, and of `value` (2027-01-01)

Part B of the CRDT laws. Before it: `2027-01-01-clock-and-counter-construction-laws.md` (part A,
laws about the maps inside the counters) and `2027-01-01-same-named-types-resolved.md` (the
checker change that lets a predicate name a function over `GCounter.T`).

## What is proved

No `@[trusted]`, no new `@[assume]`, no admitted lemma. Every merge law is about one actor.

**`CRDT.GCounter`** (`stdlib/crdt.march`): ghost functions `counts`, `slot`, `tally`,
`well_formed`, `count_ok`, `non_negative`.

- `new_is_empty`; `increment_keeps_well_formed`, `count_after_increment`,
  `slot_after_increment_other`, `increment_keeps_count_ok`; the same four for `add`
  (`count_after_add`: the count plus `n`, and the count for a negative `n`).
- `merge_keeps_well_formed`, `merge_commutes`, `merge_idempotent`, `merge_associative`,
  `merge_takes_larger` (the merged count is `max_int` of the two, so at least each).
- `increment_survives_merge`: `tally(merge(increment(a, id), b), id) >= tally(a, id) + 1`.
- `increment_commutes_with_merge`: `tally(merge(increment(a, id), b), id) ==
  tally(increment(merge(a, b), id), id)` when `tally(b, id) <= tally(a, id)`.
- `value_is_total`, `value_of_new`, `value_after_increment` (`value + 1`), `value_after_add`,
  `steps_keep_non_negative`, `non_negative_count_ok`, and `value_after_merge`:
  `value(merge(a, b)) >= value(a)` for a well-formed `a` and a `b` with no negative count.

**`CRDT.PNCounter`**: `ups`, `downs`, `up_slot`, `down_slot`, `up_count`, `down_count`,
`well_formed`, `count_ok`; `new_is_empty`, `increment_keeps`, `count_after_increment`,
`decrement_keeps`, `count_after_decrement`, `merge_keeps_well_formed`, `merge_commutes`,
`merge_idempotent`, `merge_associative`, `merge_takes_larger`, `value_is_total`,
`value_of_new`, `value_after_step` (increment `+1`, decrement `-1`).

**`CRDT`, count maps**: `total_after_add`, `add_count_keeps_nonneg`, `nonneg_count_ok`,
`max_merge_total`.

**`Map`, String keys and `Int` values** (`stdlib/map.march`): `total(m)` (the sum of the
values), `values_nonneg(m)`, `add_value` (a fold step, runtime). `total_after_insert` and
`str_total_after_insert` (the sum after an insert, by induction over the trie: empty, leaf,
bucket, split, branch with a replaced or an added child), `total_empty`, `fold_add_value`
(`fold(m, acc, add_value) == acc + total(m)`), `empty_values_nonneg`,
`insert_keeps_values_nonneg`, `get_values_nonneg`, `max_merge_total` (a merge with
`Math.max_of` does not lower the sum of the first map and keeps `values_nonneg`).

**`Hamt`, the dense child list**: `total_by(xs, w)` and `all_by(xs, p)` with
`total_replace_at`, `total_insert_at`, `all_replace_at`, `all_insert_at`.

## A law that is false as first stated

"`increment` commutes with `merge`" is false without a condition:
`merge(increment(a, id), b)` and `increment(merge(a, b), id)` differ when `b` counts more for
`id` than `a`. With `a = {x: 1}`, `b = {x: 5}`: the first is `{x: 5}` (the increment to 2 is
absorbed by the larger count), the second `{x: 6}`. This is the counter working as designed
(each replica must count under its own actor name, and then no other replica is ever ahead
of it for that name), not a bug; the law carries the condition, and
`increment_survives_merge` is what holds without it.

## What is not proved (bounded)

- **`value(merge(a, b)) >= value(b)`.** The merge inserts `b`'s entries into `a`, so the proof
  for `a` follows the loop. For `b` it needs "two maps with the same counts have the same
  sum", and nothing yet says a sum depends only on the lookups (two tries with the same
  entries can differ in shape).
- **`value(c) >= 0`** for a counter with no negative count.
- **The sum laws are for `Map(String, Int)`**, not `Map(k, Int)`: a law cannot name a generic
  function as a value (`specs/todos/2027-01-01-generic-function-as-value.md`).
- `GCounter.equal`, `PNCounter.equal` and `entries` against `slot`.

## Runtime changes

- `GCounter.value` and `PNCounter`'s sum pass `Map.add_value` (new, public) to `Map.fold`
  where they passed the lambda `fn (acc, _k, v) -> acc + v`.

## Checks

On the tree of this commit (the base branch, with main, merged in). z3 4.16.0.

- `--check --stdlib-source` of each module as the entry: `hamt` 288 rows proved and the 3
  skips it had, `map` 781, `vector_clock` 42, `crdt` 75 (25 before), `math` 29,
  `unrestricted_laws` 611, `general_laws` 880, `value_laws` 1051; none violated.
- `stdlib/lemmas.verified`: 4318 lemmas (4215 after the merge, 103 new), fresh.
- Planted bugs (`reflect-stdlib-list`): 20 new cases, all pass, and the "admitted from the
  manifest" case with the new lemmas listed. An increment by two, and by none; an `add` that takes a
  negative amount; a new counter that already counts; a `value` that starts at one; a
  `PNCounter` merge that joins the decrements with the other side's increments; a decrement
  that counts up; a `value` that adds the decrements; a join that keeps the smaller value; a
  fold step that adds one more; a bucket insert that keeps the old entry; a merge that
  overwrites; a sum that skips a bucket; a bucket check that lets -1 through; a list replace
  that keeps the old element; a list insert that drops the element; a reversal that drops
  elements.
- The counterexample to the unconditional commuting law, run interpreted and compiled:
  `merge(increment(a), b)` has value 5 and `increment(merge(a, b))` has value 6.
- Behaviour: the probes of part A print the same with the old and the new stdlib, interpreted
  and compiled. Benchmark of `value` and `sum` in a loop (`--opt 2`): 0.84 s before, 0.83 to
  0.97 s after, same peak memory.

Not run with this commit: the audit baseline (regenerated in the last commit of the series),
the ordinary suites, the leak check and the full refinement suite (run on the last tree).

## Correction (2027-01-01, the commit after part D)

The ghost function for "the count of an actor" was first named `GCounter.count`. With the
standard library loaded as a library, `--check` of ANY program that used `CRDT` then failed:

    stdlib/crdt.march:435:13: error: `count` is ghost code, but another declaration visible
    here is also named `count`, so its calls cannot be told apart and erased. [ghost_misuse]

It did not fail with `crdt.march` as the entry, which is how the modules were checked, and the
tests read report rows and not the exit code. The commits of parts B, C and D have this error.
The function is `GCounter.tally` now; eight programs that use the four CRDTs check with exit
0, and the tests of `pred-names` that use the library's counters assert that the output has
no error.

