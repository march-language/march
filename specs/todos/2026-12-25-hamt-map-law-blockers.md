# What is still missing before `Map.get(Map.insert(m, k, v), k) == Some(v)` proves

Logged 2026-12-25, after `specs/progress/2026-12-25-stdlib-hamt-laws.md`. The bitmap, dense
list and one-branch laws are proved. The law about the whole trie is not. In order:

1. **`hamt_get`, `hamt_insert` and `hamt_remove` are not reflected (R2).** They recurse on
   `List.nth(children, idx)`, which is not a component of the matched node, so the checker
   sees no termination argument (`not-decreasing`, `no-int-parameter`). `List.nth` is also
   out of the logic because it calls `panic` (R4). Once R4 allows a `panic` behind a proved
   precondition, the recursion still needs a metric: a node-count measure on `HEntry` and a
   law that a child read by `List.nth` is smaller, or a lookup written as a structural walk
   of `children`.
2. **The branch laws are about the expressions, not the arms.** `branch_insert_then_get` and
   `branch_insert_keeps_others` state the arm of `hamt_insert` as
   `list_insert_at(children, bitmap_rank(bitmap, slot), leaf)` under `bitmap_set`. A slip
   inside `hamt_insert` itself (the wrong index variable) is not caught until item 1 is done.
   The same laws for the replace arm and for `hamt_remove`'s delete arm are not stated yet;
   the list and bitmap laws they need are there (`list_replace_at_*`, `list_delete_at_*`,
   `bitmap_has_clear*`), except "clearing a lower slot lowers a rank by one" and
   "`int_popcount` drops by one".
3. **No well-formedness predicate.** The branch laws assume
   `len(children) == int_popcount(bitmap)` and `bitmap >= 0`. A proof over the trie needs
   an inductive `wf(node, level)` (that, plus: every leaf and bucket under slot `s` at level
   `l` has `hash_slot(h, l) == s`) and a lemma that `hamt_insert` and `hamt_remove` keep it.
4. **`make_branch`, `collision_insert`, `collision_remove`, `hamt_fold` capture variables in
   a nested loop (R1).** Lift them as `list_insert_at` was lifted.
5. **The laws need facts about `eq` and `hash_fn`.** `get` after `insert` is true only when
   `eq` is reflexive on the key and `hash_fn` is a function. A lemma cannot take a function
   parameter with a property; `@[symbolic]` lemmas only relate calls. `Map` passes fixed
   closures, so the law may be easier stated on `Map`'s specialisation.
6. **`same_path` against `hash_slot` does not prove.** "Two hashes are on the same path
   exactly when their seven slots agree" is true, and it is what makes a collision bucket
   correct. Only level 0 proves: the solver does not relate `(a div 2^15) mod 32` to
   `a mod 2^30` inside the reflection step limit. It needs either a lemma chain over the
   digits or a bit-vector encoding.
7. **An expression as a lemma argument can be an unreflectable subject.** Passing
   `len(acc) + j` or `int_shr(b, 1)` to a parameter with a refinement (`_ >= 0`,
   `_ < len(acc) + i`) reports `unreflectable-subject` and the call gives no fact. The
   workaround used: take the value as its own parameter with an equality refinement
   (`pos : {Int | _ == len(acc) + j}`), or state the condition in the theorem
   (`b < 0 || ...`) instead of on the parameter.
8. **`@[decreases(len(xs))]` was needed on three lemmas** (`nth_*_go_before`) whose recursion
   is structural on `xs` under an `if`. Without it the checker reported `invalid_lemma` (L4,
   "cannot prove the recursion terminates"). The sibling lemmas with the same body shape
   (`nth_*_go_hit`, `nth_*_go_after`) needed no annotation; the three that did have a last
   parameter refined by `_ < len(acc) + i`. The cause was not investigated.
9. **`int_popcount` has no step for a negative value**, so the popcount laws carry `b < 0 ||`.
   A bitmap is never negative; nothing states that as a type.

**2026-12-30, later:** `hamt_get` terminates by `7 - level` and is defined for any `eq`
(`specs/progress/2026-12-30-lemmas-over-functions.md`), so item 1 is done for lookup, and item 5's
"a lemma cannot take a function" no longer holds. `hamt_insert` and `hamt_remove` are still out.

**2026-12-30:** `Map`, `Set` and `HashMap` now call `Hamt`'s bitmap and list helpers, so the laws
proved here cover all four. Lookup on its own is proved outside March by
`scripts/check-map-lookup.py`; insertion and removal are not.

**2026-12-31:** `Map.get` after `Map.insert` is proved, with the frame laws and "insert keeps
every path well formed" (`specs/progress/2026-12-31-map-lookup-laws.md`). Of the items above:
1 (for `Map`: `node_get`, `node_insert`, `node_remove` are reflected; the root cause that no
lemma could use them was the encoding of a datatype that holds a list of itself), 2 (the
laws are about the arms: one step lemma per arm), 3 (`path_ok`, along one path), 4 (for
`Map`), 5 (`hash` is an unknown function in the logic; `cmp` is a lemma parameter) and 6
(`apart_step`, `apart_end`: a chain over the shifts) are done. Still open: `Hamt`'s own
`hamt_insert` and `hamt_remove`, items 7 to 9, and what
`specs/todos/2026-12-31-map-global-invariant.md` lists.
