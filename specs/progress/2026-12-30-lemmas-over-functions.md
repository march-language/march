# Lemmas over functions

**Done:** 2026-12-30. `lib/refinecheck/fn_value.ml`, `refine_reflect.ml` (`generic_units`).

A lemma may take a function: `cmp : a -> a -> Bool` stands for any total, pure function of that
type. Before, only `@[symbolic]` lemmas could, and those check one fixed shape without induction.

## How it works

- **A function is a value.** Its sort is the datatype `$Fn(a, b)` (`Refine_encode.fn_adt`), and
  `apply(f, x)` (`Reflect_state.apply_sym`) is a symbol with no definition. A proof gets congruence
  and nothing else.
- **Calls become applications.** `Fn_value.rewrite` runs before the analysis. In a lemma that takes
  a function, `cmp(x, y)` becomes `$apply($apply(cmp, x), y)`, one per argument, so the two-step form
  `let f = cmp(x)`, `f(y)` is the same term. Later passes see ordinary calls.
- **`g(xs, cmp)` has a definition for any `cmp`.** `generic_units` holds the functions whose only
  blockers are their own function parameters: taking, calling, capturing (a local `fn`) or passing on
  one. Their bodies translate with calls through a value as applications.
- **Assumptions about the function** are ghost functions that take it (`total_with(x, xs, cmp)`). No
  quantifier was needed.

## Why it is sound

A function in a running program may read a clock, print or panic, so `g(x, f)` twice need not
agree. The definition of a `generic_units` function is therefore used only at calls inside a lemma
that takes a function and inside the bodies of other such functions (`note` in `install`), and a
function-typed binder has a sort only there (`Refine_encode.fn_sorts`). A function's own name or a
lambda is not accepted as a value in such a lemma.

`test/test_refine_fn_lemma.ml` (group `reflect-fn-lemma`) holds the cases that must not prove: two
calls of an unknown program function, the same after a lemma call, `P.h` against `Q.h`,
injectivity, symmetry, and a sort without the assumption that `cmp` is total.

## Stdlib laws

- `Sort`: `insertion_sort_in_order` (no element is strictly before the one ahead of it) and
  `insertion_sort_keeps_elements` (same multiset), with **no** assumption about `cmp`: the sort asks
  it both ways. Code change: the loop is the private top-level `insert_all`, so a lemma can name it.
- `OrderedMap`: `tree_insert_avl`, `tree_delete_avl`: the whole insertion and removal keep the AVL
  invariant and change the height by at most one.

Mutation tests: 4 new in `reflect-stdlib-list`.

## Termination of the trie walks

`Array.get`'s walk has the metric `shift`, `Hamt`'s lookup and removal the metric `7 - level`. Each
branch tests the metric first; the test never fails on a trie the module built. `Array.get` is now
reflected, and `hamt_get` is defined for any `eq`.

Tried and not used: a walk of the child list by a second function (about 7% slower in a loop of
lookups), and a ghost node count as the metric (it needs the index to be in range, which the
code does not check).

## Not done

See `specs/todos/2026-12-30-lemmas-over-functions-limits.md`.

## Found by the full refinement suite, fixed in the same PR

- **A false claim proved.** A program function that takes a function has a definition "for any
  function", and the calls in its body were resolved for that definition by source position. The
  check of the body itself read the same entries, so
  `need0(len_map(xs, f) - len_map(xs, f))` proved, although `f` may count or print. Such a call is
  now marked `Reflect_state.definition_only` and resolves only while a definition is built
  (`fn_sorts`). Test: `reflect-fn-lemma`, "a program function that takes a function", with the RED
  control `MARCH_REFLECT_PERTURB=fn-definition-sites`.
- **The coverage audit called five enforced theorems unenforced.** It matches a refinement with its
  source by text, and the `$apply` rewrite changes the text. It now reads the declarations from
  before the rewrite.
- **Every program was checked twice.** `Hamt`'s walks tested `level < 7 && bitmap_has(..)`; the pass
  that decides a metric before the logic exists dropped the whole condition. `level` now has a test
  of its own.
