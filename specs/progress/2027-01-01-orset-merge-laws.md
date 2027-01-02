`[P1]` `CRDT.ORSet.merge`, one key at a time (2027-01-01)

Part D of the CRDT laws. Partial: the merge laws in what `contains` observes, and the laws of
`add`, `remove` and `contains` for a key, but not associativity of `merge`.

## Findings

Both in `specs/todos/2027-01-01-orset-reused-tags.md`, with their programs; both run the same
interpreted and compiled, and with the standard library as it was before.

1. `merge(s, s)` drops an element when one tag was given to two elements and one of them was
   removed: `contains(r, 2)` is `true` and `contains(merge(r, r), 2)` is `false`. The doc
   comment of `merge` says it is idempotent.
2. `elements(merge(a, b))` is `[10]` and `elements(merge(b, a))` is `[20]` when the two sets
   hold different elements under one key. Documented ("the element stored in `a` is kept"),
   so the law "commutative in what `elements` observes" is false by design; it holds of
   `contains`.

## What is proved

No `@[trusted]`, no new `@[assume]`, no admitted lemma, no checker change
(`stdlib/crdt.march`, 66 lemmas of which 19 are public, the rest steps; `stdlib/map.march`, 2).

The set is described one key and one tag at a time: `tags_at(s, k)` (the live tags stored for
a key), `holds(s, k)` (it has one: what `contains` answers for an element with that key),
`buried(s, t)` (the tag is tombstoned), `well_formed(s)` (both maps are).

- `live_tags_empty`: the live tags of a list are none exactly when no tag of it is alive
  (`any_alive`); `any_alive_append`.
- `tags_after_merge(a, b, q)`: `tags_at(merge(a, b), q)` is
  `live_tags(append(tags_at(a, q), tags_at(b, q)), tombs(merge(a, b)))`: the tags of both, those
  of `a` first, without duplicates and without any tag tombstoned in either set.
- `buried_after_merge`: a tag is tombstoned in the merge exactly when it is in `a` or in `b`.
- `merge_keeps_well_formed`.
- `holds_after_merge`: a key is in the merge exactly when one of its tags, from either set, is
  tombstoned in neither.
- `merge_commutes`: `holds(merge(a, b), q) == holds(merge(b, a), q)`.
- `unseen_tag_survives` (add wins): a tag of `q` in either set that neither set has tombstoned
  keeps `q` in the merge. A remove tombstones only tags its replica held, so a concurrent add
  with a new tag survives.
- `merge_self`: `holds(merge(a, a), q)` is `live_at(a, q)`, "some tag of `q` is not
  tombstoned". `merge_idempotent`: so `holds(merge(a, a), q) == holds(a, q)` for a key with no
  tombstoned tag stored (finding 1 is a key that has one).
- `new_is_empty`.

`add`, `remove` and `contains` compute the key and call `add_at(s, k, elem, tag)`,
`remove_at(s, k)` and `holds_key(s, k)`; the laws are about those three (a law cannot call a
function that takes `to_key`):

- `holds_key_is_holds`: `contains` answers `holds` of the element's key.
- `remove_keeps_well_formed`, `gone_after_remove` (the key is not in the set),
  `tags_after_remove_other` (every other key is as it was), and `buried_after_remove`: a tag is
  tombstoned after a remove exactly when it was before or was one of the key's tags.
- `remove_spares_unseen_add` (a remove only removes what it has seen): after `a` removes `k`
  and merges with `b`, `k` is in the set when `b` holds a tag for it that `a` did not hold and
  that neither has tombstoned.
- `add_keeps_well_formed` (and an add tombstones nothing), `holds_after_add`: after an add with
  a tag that is not tombstoned the key is in the set, and every other key is as it was.

With `new_is_empty` and `merge_keeps_well_formed`, every function that makes a set keeps
`well_formed`.

Under them: what the two loops of `merge` store for a key (`join_hit`, `join_miss`,
`rebuild_hit`, `rebuild_miss`, each by induction over the entries of a map), and
`Map.str_matching_cons` and `Map.str_entries_match_get` (the entries of a well-formed map
that have the key `q` are the one `get` finds, or none).

## What is not proved (bounded)

- **Associativity** of `merge` in membership. It needs which TAGS are in
  `live_tags(ts, dead)` (`t` is in it exactly when `t` is in `ts` and not tombstoned), not only
  whether it is empty; the loop's invariant for that is per tag and was not written.
- **`add(s, e, to_key, tag) == add_at(s, to_key(e), e, tag)`** and the same for `remove` and
  `contains`: one line of code each, by reading.
- **"No stored tag is tombstoned"** as an invariant of the sets the API builds. It is false
  when a tag is reused (finding 1), so `merge_idempotent` keeps its condition.
- **`elements`, `size`, `equal`**.

## What had to change in the code

- `add`, `remove` and `contains` call `add_at`, `remove_at` and `holds_key` with the key.
- The loops are named functions (`live_go`, `bury`, `join_go`, `rebuild`) where they were
  closures and a `List.fold_left`, over `Map.raw_get`, `raw_insert`, `raw_remove`, `raw_empty`.
  Each takes the comparator as an argument: the checker reads a recursive function that is
  handed `Map.str_cmp` and not one that names it.
- `merge` joined the two maps with `Map.merge_with` and a lambda; it now runs `join_go`, the
  same loop with the joining function written in (`merge_with`'s laws cannot be used with a
  joining function that is generic in the element type:
  `specs/todos/2027-01-01-generic-function-as-value.md`). The tombstones still use
  `Map.merge_with`, with the named `CRDT.keep_first`.
- **The entry of the map is a private constructor `Kept(elem, tags)` where it was the pair
  `(elem, tags)`.** The checker does not read a map or a list whose values are pairs holding a
  list (`specs/todos/2027-01-01-tuple-with-list-as-map-value.md`); with a constructor it does.
  `T(a)` is a `ptype`, so no program sees the difference.

## Checks

On the tree of this commit. z3 4.16.0.

- `--check --stdlib-source` of each module as the entry: `crdt` 184 rows proved (86 before),
  `map` 783 (781), `hamt` 288, `vector_clock` 47, `unrestricted_laws` 611, `general_laws` 880
  (its `ORSet` laws included), `value_laws` 1051; none violated, no new skip.
- `stdlib/lemmas.verified`: 4401 lemmas (4333 before, 68 new), fresh.
- Behaviour: three probes (the four cases of the findings; 120 adds, 24 removes and merges in
  three groupings, with the raw order of `elements`; the probe of part A) print the same with
  the stdlib from before this work and with this one, interpreted and compiled.
- **Leak check** (`--rc-trace`, `MARCH_TRACE_GC=1`, `scripts/gc-trace-report.py`): the large
  probe has 1 object live at exit before and after (a string from `println`; 596,765 events,
  50,150 objects after). The first reshape had 259: see
  `specs/todos/2027-01-01-nested-pattern-field-leak.md`. The small probe has 4 live before and
  after (the older leak noted in that todo).
- Benchmark (30,000 rounds of add, remove, contains and a merge every 500; `--opt 2`; six
  alternating runs, loaded machine): 2.16 s before (1.91 to 2.52), 2.34 s after (2.19 to
  2.48); an earlier six: 2.13 s and 2.17 s. Peak memory 10.0 MB before, 10.0 MB after.
  So no change in memory and a time difference inside the spread, with the mean 2 to 8 percent
  up: not shown equal.
- Planted bugs (`reflect-stdlib-list`), 13 new cases, all pass: live tags that keep a
  tombstoned tag; a join that drops the second side's tags; a merge that keeps only the first,
  or only the second, side's tombstones; a rebuild that stores an entry with no live tag; a
  join loop that overwrites; a new set with a tombstone; a remove that tombstones nothing; a
  remove that leaves the key in the map; an add that drops its tag; a `contains` that answers
  the opposite; a String order that is not strict, and one that takes two strings of one
  length as equal (`str_matching_cons`, `str_entries_match_get`).
- `pred-names` 33 of 33. (A first run of it failed 9 cases: it ran while the lemma manifest was
  being rewritten and four other checks were running. Rerun alone: 33 of 33.)
- `scripts/stdlib-law-coverage.py --minimum 50 --check-operations`: passes, 1445 of 2839
  public functions (50.90%). **It failed on the three commits before this one**: seven
  operation laws in `stdlib/laws/` pinned the old shapes of `VectorClock.new` and `sum`,
  `GCounter.new` and `value`, `PNCounter.new`, `LWWRegister.merge` and `ORSet.new`. They are
  updated here. I had not run the script for parts A to C.
- `scripts/check-map-lookup.py --mutations` fails with "expected one mutation site in
  int_cmp". Not from this work: the script replaces the text
  `fn int_cmp(a) do fn b -> a < b end`, which the commit this branch started from
  (`6d58a5e3`) had already rewritten. Left as found.

Not run with this commit: the audit baseline (the next commit), the ordinary suites and the
full refinement suite.
