# Laws for the replay window, BigInt products, and the AVL trees; one copy of the trie helpers

**Done:** 2026-12-30. 88 new lemmas, all in `stdlib/lemmas.verified`.

## `NetFrame.window_accept`: each frame number is accepted once

The window state is `(hi, mask)`. `window_fresh(hi, mask, n)` (ghost) says whether `n` would
still be taken.

- `window_accept_iff_fresh`: `window_accept` returns `None` exactly for a number that is not
  fresh.
- `window_accept_exact`: after `seq` is accepted, every number `n` is fresh exactly when it was
  before, `n != seq`, and `n` is less than 32 below the new `hi`. So a replay is refused, and
  accepting one frame never refuses another that is still in the window.
- `window_refuses_replay`, `window_accept_state` (the mask stays a 32-bit number, `hi` never goes
  down).

The laws assume `0 <= mask < 2^32`, which the start state `(-1, 0)` has and `window_accept_state`
keeps. Bits are proved as in `Hamt`: halve the mask, step the position down.

Code change: the shift `int_and(int_shl(mask, shift), 4294967295)` is now `window_slide`, which
moves the mask one place at a time and drops the top bit first. For a shift of 30 or 31 the old
expression left the `Int` range before the mask was cut back to 32 bits: the result was right, but
the logic has no value for it. Checked on 4000 frame numbers (in order, reordered, repeated, gaps
of 29 to 100) against a Python model that keeps a set: same answers, interpreted and compiled.

## `BigInt`: exact product, and division by one limb

- `to_integer_mul`: `to_integer(mul(a, b)) == to_integer(a) * to_integer(b)`, from
  `value_mul_digits` and `value_mul_onto` (one limb of the second factor at a time).
- `value_div_digit`: `a == q * d + r` and `0 <= r < d` for `div_digit(a, d)`, `d > 0`.

Code change: the loops of `mul_digits` and `div_digit` are the private top-level `mul_onto` and
`div_go`; `div_digit` no longer reverses its quotient twice, and panics on a limb that is not
positive (it used to stop with a division by zero; no caller passes one). 160 products, quotients
and remainders of numbers up to 40 digits, both signs, agree with Python, interpreted and
compiled.

## `SortedSet` and `OrderedMap`: the tree stays an AVL tree

`tree_avl(t)`: every stored height is right and the sides of every node differ by at most one.
No running code changed.

- `balance_restores_avl`: for two AVL sides that differ by at most two, `balance` returns an AVL
  tree as high as a node over them, or one level lower after a rotation.
- `insert_step_avl`, `delete_step_avl`, `delete_root_avl`: one level of an insertion or removal
  keeps the invariant and changes the height by at most one.
- `delete_min_avl`, `delete_min_list`: removing the smallest element, by induction over the tree.
- `balance_keeps_list` (and one per rotation): the elements and their order do not change.
- `avl_height_is_depth`, `tree_size_is_length`.

The proofs state what each operation returns as lemmas (`rotate_right_node`, `rotate_left_node`,
`balance_single`, `delete_min_node`), not as `assert`s. An `assert t == u` in a lemma's body is
typechecked as ordinary code and needs an `Eq` on the tree type; `--check` hides that error for a
stdlib file. Use `march --check --stdlib-source stdlib/<file>` to see it.

The same hiding covered lemma calls whose argument held an `if` or a `/`
(`lemma_argument_impure`; the proofs held, the calls were refused). Each such argument is now a
ghost function (`window_kept`, `step_quotient`, `step_remainder`, `half` in `Decimal`), and a test
in `reflect-stdlib-values` checks the six modules as the entry file.

`OrderedMap`'s laws are `SortedSet`'s with a value beside each key.

Not covered: the recursion of `tree_insert` and `tree_delete` themselves. They take the
comparator, and a lemma cannot take a function. The step laws are its inductive step.

## `Map`, `Set`, `HashMap`: `Hamt`'s helpers instead of copies

`hash_slot`, `bitmap_has`, `bitmap_rank`, `bitmap_set`, `bitmap_clear`, `list_insert_at`,
`list_replace_at` and `list_delete_at` were in all four modules. `Hamt`'s are proved, so they are
now `@[stdlib_internal]` functions of `Hamt` that the other three call, and the copies are gone.
`Set` keeps its own `insert_at`, whose result type carries the set of elements.

`Map` can no longer be loaded without `Hamt`. The stdlib manifest and the browser build already
load `hamt.march` first; the OCaml test harnesses that load one file at a time now add it.
`scripts/check-map-lookup.py` (the independent induction proof of `Map.get`) reads the shared
helpers from `Hamt`: still 46 obligations and 9 counterexamples. A one-line edit of the sample
program now changes 84 functions instead of 90 (`unit-stability` pins lowered).

Measured at `--opt 2`: a program of 200,000 inserts, look-ups and removals on the three types
prints the same and takes 5.1 s instead of 5.9 s; `bench/hash_map_bench.march` is 13 to 20% faster.

## Tests

`reflect-stdlib-list`: 12 mutation tests (a window that does not record a number, a slide one
place short, a partial product at the wrong place, a wrong sign, a dropped remainder, a double
rotation never taken, a wrong height, swapped subtrees, no rebalancing after a removal, ...).
Library-mode skips (`--stdlib-source --refine-report stdlib/list.march`): 76; none of the new
proofs leaves a precondition or a `uses:` row. Audit baselines: `(user + stdlib)` +80.

## Not done

`List.zip`, `unzip`, `split_at`, `enumerate` and `concat` already had their laws; the todo that
asked for them is updated. `Sort`, `Array`, `Map.get` after `Map.insert`, the `CRDT` and
`VectorClock` merges, and the text parsers still wait on the checker. `Array`'s loops were left
alone on purpose: comments there record leaks caused by other shapes of the same code.
