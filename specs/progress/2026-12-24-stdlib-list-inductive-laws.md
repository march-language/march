# Stdlib `List` laws that need induction: take/drop composition, sort (2026-12-24)

## Why

Most of the stdlib's recent lemmas are instances at a fixed shape (`[x, y]`, `Some(x)`), which a
caller also gets by unfolding. The laws a caller cannot get that way are the ones over a list of
any length, and `List` had none that compose `take` with `drop`, and for `sort` only the two
specification laws (`sort_is_nondecreasing`, `sort_preserves_multiset`).

## What

20 public `@[lemma]`s in `stdlib/list.march`, each proved by induction, plus 9 private helper
lemmas. No function body changed; lemmas are erased before compilation.

- **`take` / `drop`:** `drop_drop`, `take_take`, `drop_take`, `take_cons`, `take_nil`,
  `take_beyond`, `drop_beyond`.
- **Indexing:** `nth_opt_drop`, `nth_opt_take`, `nth_opt_reverse`.
- **`sort`:** `len_sort`, `sort_sorted` (a nondecreasing list is a fixed point),
  `sort_idempotent`, `sort_reverse`, `sort_append_comm`, `sort_append_sort`, `sum_int_sort`.
- **Multisets:** `multiset_reverse`, `occurrences_append`, `occurrences_reverse`.

The private helpers are `take_onto_acc` (`take`'s loop with any accumulator is the reversed
accumulator followed by the loop from `Nil`; `take_cons` follows from it and makes induction
over `take` possible), `insert_int_comm` (two insertions commute; every order-independence law
of `sort` rests on it), `insert_int_head`, `len_insert_int`, `sort_insert_int`,
`sort_append_cons`, `sort_append_insert`, `sum_onto_insert_int` and `multiset_reverse_onto`.

## Proof notes

- A lemma body cannot call `len`, and a theorem with `len(xs) - 1 - i` as a call argument did
  not prove through its own recursive call. `nth_opt_reverse` therefore takes the mirrored index
  as a third parameter `j : {Int | _ == len(xs) - 1 - i}`.
- `take` is a wrapper over `take_onto`, so each step through it needs an `assert` naming the
  unfolded term (`reflect-fuel` otherwise). `reverse(Cons(x, Nil)) == Cons(x, Nil)` also needs
  its own assert.

## Tests

`test/test_refine_stdlib_list.ml`, group `reflect-stdlib-laws`: 8 new cases. Each checks that a
caller's contract is proved with the lemma call and not proved without it (`drop_drop`,
`take_take`, `take_beyond`, `sort_idempotent`, `sort_reverse`, `sort_append_comm`,
`sum_int_sort`, `len_sort`). The manifest-admission case lists the 20 new names.
`stdlib/lemmas.verified` is regenerated.

## Not done, and why

- **Laws about `map`, `filter` and other higher-order functions** (`len_map`, `map_append`,
  `filter_append`): a lemma cannot take a function parameter (`invalid_lemma` L2).
- **`last`, `minimum_int`, `maximum_int`:** they call `panic`, so they are not reflected and a
  theorem that names them is `unreflectable-predicate`. `last(append(xs, [x])) == x` and
  `minimum_int(xs) <= maximum_int(xs)` were written and dropped.
- **`drop_last(xs) == take(xs, len(xs) - 1)`:** the proof needs `len` as a lemma-call argument.
