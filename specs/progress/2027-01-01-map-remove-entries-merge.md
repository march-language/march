# `Map`: what the invariant buys: remove, entries, fold, `merge_with`

**Done:** 2027-01-01. `stdlib/map.march`. No checker change. Follows
`2026-12-31-map-trie-invariant.md` (the invariant `Map.well_formed`).

## What is proved

From the code, with no `@[trusted]`, no admitted lemma and no new `@[assume]`. `cmp` and `f` are
any pure functions and the key type is any type; what a law needs is in its condition.

**Lookup after remove, in a whole trie** (`raw_get`, `raw_remove`: the code `get` and `remove` run).

- `Map.get_after_remove`: the removed key is gone, in a map that satisfies the invariant, for a
  key that is equal to at most one stored key (`one_match`).
- `Map.get_after_remove_other`: every other key keeps its answer: a key with another hash, or
  one that is not equal to the removed key when no stored key is equal to both (`unbridged`).

The case stage 1 could not reach is the lone leaf or bucket that `node_remove` puts in the place
of its branch. `lone_slot` shows its hash has the first occupied slot of the branch at that
depth, so it answers every lookup as the branch did (`remove_branch_get_lone`).

**The entries against lookup.**

- `Map.entries_match_get`: the entries that a key matches (same hash, equal under `cmp`:
  `Map.matching`) are exactly the one `get` finds, with its value, and none when `get` finds
  nothing: `matching(entries(m), key, cmp) == opt_cons(raw_get(m, key, cmp), Nil)`. For a map
  that satisfies the invariant and a key with `one_match`.
- `Map.to_list_match_get`: the same for `to_list`.

A match is "same hash and equal under `cmp`" and not `==`: `==` at a key type has no meaning in
a ghost function, and a comparator may call two keys with different hashes equal, which `get`
never does.

**`fold` against the entries.**

- `Map.fold_over_entries`: `fold(m, acc, f) == fold_pairs(acc, entries(m), f)`, for any `f` and
  any map (no invariant needed). `fold_pairs` is a left fold over a list of entries.

**Lookup after `merge_with`.**

- `Map.get_after_merge_with`: looking a key up in the merge gives the combination of the two
  lookups, `merge_opt(raw_get(a, q, cmp), raw_get(b, q, cmp), f)`: the answer of `a` when `b`
  has none, else `b`'s value `vq`, or `f(x)(vq)` when `a` holds `x` (`Map.merge_val_new`,
  `Map.merge_val_both`).
- `Map.get_after_merge_with_absent` and `Map.get_after_merge_with_present`: its two cases, each
  with only the conditions that case needs.
- `Map.merge_with_keeps_well_formed`.

## The conditions of the merge laws, and why they are there

`merge_with(a, b, f, cmp)` puts the entries of `b` into `a` one by one. The laws hold when
every step is as `Map.merge_steps(entries(b), a, q, f, cmp)` says: the entry's key is equal to
at most one key stored so far, and when it has the hash of `q` and is not equal to `q`, no key
stored so far is equal to both. An equality that is transitive makes every step satisfy this,
but "transitive" cannot be said once (no quantifier over keys), so the condition names each
step. The second law also asks that `q` be the very key `b` stores (`first_key(entries(b), q,
cmp) == Some(q)`) and equal to itself: a stored key that is only equal to `q` is put into the
first map in its place, and what `get` then finds for `q` depends on the comparator.

For one comparator whose equality is `==` (such as `Map.str_cmp`) every one of these conditions
is a fact. They cannot be discharged today: a lemma may not name a function
(`invalid_lemma (L2): it names Map.str_cmp as a value`). See item 1 of
`specs/todos/2026-12-30-lemmas-over-functions-limits.md`.

## Code changes in `Map`

Same results and the same order for every map: the probe and the numbers are below.

- `entries` (and `to_list`, which calls it) no longer folds with a closure and reverses. It is
  `node_entries(node, Nil)`: a walk that takes no callback and puts each entry in front of the
  entries that follow. One allocation per entry, nothing reversed. The walk is at most 7 levels
  of at most 32 frames deep.
- `node_fold`'s two loops are functions of their own (`fold_pairs`, `fold_children`) instead of
  closures that capture the callback. `fold_pairs` is public (`@[stdlib_internal]`): the fold
  law names it.
- `merge_with`'s loop is `merge_go`, a function of its own, and calls `raw_get` and
  `raw_insert` (the bodies of `get` and `insert`). The value it stores is `merge_val`.
- The symbolic lemmas `entries_in_fold_order` and `to_list_in_fold_order` are gone: they pinned
  `entries` to "fold with a collector, then reverse", which is no longer the code. The laws
  above say more: `fold_over_entries` ties `fold` and `entries` for every callback.
- Four symbolic lemmas elsewhere pinned a wrapper of `Map.entries` or `Map.to_list` to the same
  fold: `CRDT.GCounter.entries_in_fold_order` (now `entries_of_map`) and, in
  `unrestricted_laws.march`, `all_registry_entries`, `channel_entries`, `clock_entries`. Each
  now says its function is `Map.entries` or `Map.to_list` of the wrapped map.
- `stdlib/laws/`: the operation law of `Map.entries` moved from `callbacks.laws` (a fold with
  a collector, reversed) to `cases.laws` (`node_entries(node, Nil)`).
- `scripts/check-map-lookup.py`: the control run drops the merge laws from its mutated copy of
  the module. Its control that breaks `node_get`'s metric leaves `raw_get` without a definition,
  and the ghost function `merge_steps`, which calls `raw_get`, is then an error.

## How

- **`entries` walks child lists; the invariant and `get` go by slots.** `entries_from(node,
  slot, tail)` is the walk from the child of `slot` on: the children from index
  `bitmap_rank(bitmap, slot)`. `entries_step_in`, `entries_step_out` and `entries_end` move it
  one slot, with `Hamt.bitmap_rank_step` and `Hamt.bitmap_rank_top`.
- **A subtree the key's hash does not lead to holds no match** (`off_path_from`): the invariant
  puts every hash in it on a path the key's hash is not on.
- **The induction is split in three** so that no query passes the 32 unfolding steps:
  `after_from` (the slots above the key's), `before_from` (the slots up to it, given the fact
  about the key's own child as a condition) and `matching_node` (the recursion into that child).
- **`fold` against `entries` is two lemmas that call each other** (`fold_node_entries`,
  `fold_children_entries`), by structure, with no level and no invariant.
- **A lemma body may not use `!=` on nodes** (it is the type's own `Eq`): a condition that
  compares lists of nodes stays in the theorem and out of the body's `if`.

## What is not proved

- `keys` and `values` against `get`. They are folds with a closure, and a theorem cannot hold
  a lambda; `keys` also carries an assumed contract (R9). `fold_over_entries` covers every
  callback but cannot be applied to one.
- The lookup law of `merge` (the loop inside it calls `insert`, which is assumed) and of
  `filter`, `from_list`, `map_values`.
- `get`, `insert`, `remove` themselves: the laws name `raw_get`, `raw_insert`, `raw_remove`.
- The conditions `one_match`, `unbridged`, `merge_steps` for a named comparator, as said above.

## Found on the way

The 51 lemmas took the standard library past the number of trusted items that fit in one
command-line argument, and `--proof-diagnostics-json` lost its `trusted_dependencies` for
every program. Fixed in the driver: `2027-01-01-trust-probe-argument-limit.md`.

## Tests

`reflect-stdlib-list`: 10 planted bugs in the code of `map.march` (remove, `node_entries`,
`pairs_onto`, `children_entries`, `node_fold`, `merge_go`, `merge_val`), each of which must
break named laws; 10 new names in the control case; 27 in the manifest-admission case.

`reflect-fn-lemma`: a lemma outside the module chains `insert_keeps_well_formed` and
`get_after_remove` and proves; the same theorem without the first call does not.

## Numbers

Old code (the commit before) against new, same compiler.

- **Behaviour.** A probe with a key type that has three hashes (every bucket operation runs),
  3000 `Int` keys, `String` keys, removals down to empty, `merge_with`, `merge`, `fold`,
  `keys`, `values`, `entries`, `to_list`, each printed as a checksum that depends on the order:
  the same 20 lines from the old and the new `Map`, interpreted and compiled at `--opt 2`.
- **Benchmark** (`--compile --opt 2`): 200k and 133k `Int` entries and 60k `String` entries;
  six rounds of `entries`, `to_list`, `fold`, `keys`, `values`, a `merge_with` of 133k into
  200k entries and one of 60k `String` entries. Five runs each, interleaved, on a machine also
  running tests: old 7.59, 7.78, 7.87, 7.75, 7.93 s (mean 7.78); new 7.60, 6.88, 6.77, 6.82,
  7.39 s (mean 7.09). Same checksum.
- **Leak check.** `--rc-trace`, `MARCH_TRACE_GC=1`, `scripts/gc-trace-report.py` on the probe:
  one object live at exit with the old code and with the new, the same one, allocated by
  `println`. None from `Map` (688,930 objects with the old code, 681,234 with the new).
- **`--check`** (private `HOME`, fresh directory, three runs, the stdlib of the invariant commit
  against this one, same compiler, on a machine also running tests, runs interleaved). A
  program that does not use `Map`: 5.41, 5.58, 5.62 s before; 5.58, 5.77, 5.46 s after. One
  that builds a `Map`: 7.82, 7.66, 7.83 s before; 7.88, 7.97, 7.70 s after. One with
  `derive Hash`: 5.17, 5.36, 5.31 s before; 5.19, 5.15, 5.25 s after.
