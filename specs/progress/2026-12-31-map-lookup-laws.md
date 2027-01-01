# `Map`: lookup after insert, proved from the trie code

**Done:** 2026-12-31. `stdlib/map.march`, `stdlib/hamt.march`, `lib/refinecheck/`.

## What is proved

98 lemmas in `stdlib/map.march` (the manifest admits each one), all from the code, with no
`@[trusted]` and no admitted lemma. `cmp` is any pure function and the key type is any type:
what a law needs is in its condition.

**At a trie node** (`node_get`, `node_insert`, any level):

- `insert_then_get`: the inserted key is found, when it is equal to itself under `cmp`.
- `insert_other_hash`: a key with another hash keeps its answer. No condition on `cmp`.
- `insert_same_hash`: a key with the same hash that is not equal to the inserted one keeps its
  answer, when no stored key is equal to both (`no_bridge_on_path`).
- `insert_keeps_path`: insert keeps the path of every hash well formed (`path_ok`).
- `split_get_first`, `split_get_second`, `split_get_other`, `split_path`: the same four facts
  for the branch that holds two entries of different hashes.

**For a map** (`raw_get`, `raw_insert`: the code `get` and `insert` run):

- `Map.get_after_insert`, `Map.get_after_insert_other`, `Map.get_empty`.
- `Map.insert_keeps_paths` and `Map.empty_paths`: every path of the empty map is well formed,
  and insert keeps it so for every key.

**For one bucket and one leaf** (`coll_find`, `coll_insert`, `coll_remove`, and `node_remove`
on a leaf or a bucket node): `bucket_insert_hit`, `bucket_insert_other`, `bucket_remove_hit`,
`bucket_remove_other`, `remove_leaf_get`, `remove_leaf_other`, `remove_bucket_hit`,
`remove_bucket_other`.

**Well formed** means, along the path a hash takes: every branch is above level 6, its bitmap
is not negative and its child list has one child per occupied slot; the leaf or bucket the
path ends in holds a 30-bit hash that is the path's hash or differs from it at this depth or
deeper. Two 30-bit hashes that agree on six slots are equal (`apart_step`, `apart_end`), so
`split` always finds a level where two different hashes part.

## What is not proved, and why

- **Removal in a whole trie.** `node_remove` pulls a lone leaf up one level when its sibling
  goes. That the leaf still answers the same needs its hash to belong under the slot it was
  in: a fact about a node off the removed key's path. `path_ok` is about one path. It needs
  an invariant over all children; see `specs/todos/2026-12-31-map-global-invariant.md`.
- **The laws name `raw_get`, not `get`.** `get`, `insert` and `remove` keep their assumed
  key-set contracts, and rule R9 keeps a function with `@[assume]` out of the logic.
  `raw_get`, `raw_insert` and `raw_remove` are their bodies (`@[stdlib_internal]`).
- **A lawful comparator cannot be said once.** There is no quantifier over keys, so "equality
  is transitive" appears as `unbridged(m, key, other, cmp)`: no stored key is equal to both.
- **"Collision buckets only at the bottom" is not a property of this trie.** A bucket sits
  wherever its leaf was: two keys with one 30-bit hash collide at any level.
- **`Set`, `HashMap` and `Hamt`'s own `hamt_insert`** have tries of the same shape and none
  of these laws.

## Code changes in `Map`

The trie functions were reshaped so the checker can read them. Same results for every map
the module builds; the differences are listed.

- `node_get`, `node_insert`, `node_remove` take the comparator, not an equality closure built
  from it (one closure less per call), and test `level >= 7` before a branch (the metric
  `7 - level`; the test never fires).
- `make_branch` and its two inner loops are `split`, a recursion at most seven deep.
- **A different hash at a bucket no longer re-inserts the bucket's entries one by one.** The
  bucket goes beside the new leaf as it is. The result is the same trie when no two entries
  of the bucket are equal under `cmp` (always, for a comparator that is an equivalence); the
  comparator is no longer called on the bucket's entries in that case.
- `coll_insert`, `coll_remove`: natural recursion (TRMC makes each one pass) instead of an
  accumulator and a reversal.
- `list_nth_safe` is `child_at`, which gives the empty node for an index outside the list
  instead of a panic. A function that can panic gets an equation only for the first child,
  so no law could cross a branch. The index is in range in every well-formed branch
  (`child_in_range`).
- `lookup_hash`, `lookup_bucket`, `leaf_result` are inlined (hash first, then the
  comparator, as before); their two lemmas are `get_leaf` and `get_bucket`.
- The node type is `MapNode` with `MapEmpty`, `MapLeaf`, `MapBranch`, `MapBucket`: the checker
  tells types and constructors apart by name, and `Hamt` and `HashMap` use `HEntry`.
  A side effect in compiled code: `Map`'s node type is no longer one of three stdlib types
  named `HEntry`, which codegen treats as colliding (boxed, with tags from the collision
  range). The pin in `test/test_ctor_tags.ml` lost `Map.HEntry`.
- `Hamt`: `bitmap_set_nonneg` is new; 26 lemmas `Map` calls are public; `hash_slot` and the
  four bitmap functions have `@[reflect(fuel: 1)]`.

Benchmark, leak check and `--check` time: see the numbers at the end.

## Checker changes

1. **A datatype that holds a list of itself, at a concrete instance** (`refine_encode.ml`,
   `nested_field_sort`). The field of `B(Int, List(Nd(k, v)))` and of `List((k, v))` was
   declared at the `Elem` instance in every instance of `Nd`, so z3 rejected each query that
   named `Nd` at concrete types. No lemma about a trie walk could prove, not even
   `find(Empty, k) == None`. This is why `hamt_get`, reflected since 2026-12-30, had no lemma.
2. **`hash(x)` is an unknown function of `x`** (`reflect_state.ml`, `hash_sym`): congruence
   and nothing else. Sound in the three runtimes, and for a program's own `impl Hash` because
   the interface is bounded by `needs ()` (`cap_bound`). `MARCH_REFLECT_HASH=0` is the A/B
   switch.
3. **A `when Hash(k)` clause is not code** (`Refine_term.code_guard`). It was walked as an
   expression, so `k` was "a value named without being called" (R7) and every function with
   a `when` clause stayed out of the logic.
4. **A lemma the manifest vouches for is admitted in the first round**
   (`gate_unverified_posts_ih ~settled`), and **counts as terminating for the induction
   hypothesis** of a lemma that reaches it (`ih_prepare`, `vouched`). A recursive vouched
   lemma calls itself, so the callee-first rule held it back to the last sweep; a recursive
   lemma of another file that called it was tried before it and failed, reported as
   `invalid_lemma` (L4). With a fresh manifest, `--check --stdlib-source stdlib/map.march`
   refused every recursive `Map` lemma.
5. Two debugging switches: `MARCH_REFLECT_DEBUG=budget` and `=ih` (march-debug skill).

## Tests

- `reflect-fn-lemma`: 5 new cases (the node type; `hash` with its RED control; a refuted
  claim about a hash value; a hand-written impl; `cap_bound` for an impl with an effect).
- `reflect-stdlib-list`: 11 planted bugs in `map.march` and one in `hamt.march`, each of
  which must break named laws, and a control (an edit of a comment leaves them proved); the
  two older `Map` mutations follow the inlined helpers; `map` is in the list of modules
  checked as the entry; 21 names in the manifest-admission case.
- `scripts/check-map-lookup.py` follows the new shapes: 46 obligations, 9 mutation
  counterexamples.

## Numbers

Old code against new, same compiler, `--compile --opt 2`.

- **Behaviour.** A probe with a key type that has three hashes (every bucket operation
  runs), 3000 `Int` keys, `String` keys, removals down to empty, `merge_with`, `fold` and
  `keys`: the same 12 lines of output from the old and the new `Map`, interpreted and
  compiled.
- **Benchmark.** 200k `Int` inserts and lookups, 67k removals, a `merge_with` of 200k into
  133k entries and 60k `String` inserts and lookups, three rounds. Five runs each,
  interleaved, on a machine also running tests: old 12.19, 12.52, 12.96, 13.57, 12.96 s
  (mean 12.84); new 12.05, 12.36, 12.40, 12.32, 11.34 s (mean 12.09). Same checksum.
- **Leak check.** `--rc-trace`, `MARCH_TRACE_GC=1`, `scripts/gc-trace-report.py` on the
  probe: one object live at exit with the old code and with the new, the same one, allocated
  by `println`. None from `Map` (389,247 objects with the new code, 415,054 with the old).
- **`--check` of a program that does not use `Map`** (private `HOME`, fresh directory, three
  runs twice): base 5.69, 5.73, 5.85, 5.66, 5.77, 6.57 s; new 5.85, 5.75, 5.82, 5.98, 5.86,
  5.80 s. Of a program that builds a `Map`: base 9.10, 9.13, 8.97, 9.04, 8.94, 8.80 s; new
  9.04, 9.05, 9.09, 9.24, 9.69, 9.48 s.
- **`--check` of a program with `derive Hash`:** base 6.49, 6.19, 5.91 s; new 7.15, 6.06,
  6.18 s. Such a program proves six `Map` laws again (item 13 of
  `specs/todos/2026-12-30-lemmas-over-functions-limits.md`).
- **`scripts/oracle-base.sh refine`** (736 fixtures against the merge base): 729 move by the
  same amount (4 more proved, 89 more trusted: the new lemmas). The other seven: `stdlib_map`
  and `stdlib_hamt` (the files themselves), two fixtures with `Hash` impls (the six laws
  proved again), one that shadows an import, `stdlib_iolist` (declares a function named
  `hash`: seven more skips, in `map.march`) and `native_entry_module_named_list` (an entry
  module named `List`: 45 more skips, all inside `Map`'s lemmas; it already had 177 inside
  the lemmas of `Hamt`, `DataFrame` and other stdlib files). No line of user code changes its verdict.
- **`scripts/oracle-base.sh ir`** (666 programs): 144 change. 95 hold `Map` or `Hamt` code.
  The other 49 (for example `bench/binary_trees.march`) differ only in the numbers of
  constructor tags (`33554500` became `33554496`): the tags of a program's own types are
  numbered after those of the stdlib types it loads, and `Map`'s node type has other names
  now. No program without `Map` code has a changed instruction, and no unchanged program
  holds `Map` code.
- **Tests on this machine.** Not caused by this change: `object-store 9` and
  `adversarial-regressions 54` need clang's sanitizer headers, which the container lacks.

