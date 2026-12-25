# String order in the reflected logic (2026-12-24)

## Why

`Membership.supersedes` and `GlobalRegistry.tiebreak` end in a `>` on two strings. The reflector
refused them (`R6: calls > at String`), so the orders the cluster's CRDT merges depend on could
not appear in a lemma. Only the numeric prefix of the membership order was provable.

## What

`lib/refinecheck/reflect_state.ml`: a new uninterpreted symbol `$strkey : $Str -> Int`
(`key_sym`), registered next to `$strcat`.

`lib/refinecheck/refine_reflect.ml`:

- R6 accepts the four comparison operators at `String`.
- The body translator maps `a < b` at String to `$strkey(a) < $strkey(b)`, and the same for the
  other three.
- `unfold` adds ground facts when a query has a key term. For every pair of compared terms and
  literals: equal keys imply equal strings. For every pair of literals: their keys are in the
  byte order of their contents. For `""`, when it is in the query: its key is at most every
  other key.

`String` stays an opaque sort. No quantified axiom is added, and a query with no string
comparison is unchanged.

## Why this is sound

March compares strings byte-wise in both backends (`memcmp` then length in
`runtime/march_runtime.c`, `String.compare` in `lib/eval/eval_runtime.ml`), which is what OCaml's
`<` on the literal contents computes. Any finite set of strings embeds in Int by that order, so
every model of the true order is a model of the encoding. The literal keys are only ordered,
never given values, so the solver cannot conclude that nothing lies between two literals.

## Laws this unlocked

- `stdlib/membership.march`: `supersedes_reflexive`, `supersedes_total`,
  `supersedes_transitive`, `supersedes_antisymmetric` (two members that each supersede the
  other agree on every field the order reads), `supersedes_follows_key`. `supersedes` is written
  as one chain of comparisons again; a guard that calls `key_cmp`, whose own guards call
  `severity`, is more nesting than the checker follows.
- `stdlib/global_registry.march`: `tiebreak_reflexive`, `tiebreak_total`, `tiebreak_transitive`.
- `stdlib/consistent_hash.march`: `ring_insert_length` only. See the open items.

## Tests

`test/test_refine_stdlib_list.ml`, `string_order_tests`: twelve order laws that must prove and
six false statements that must not (any two strings ordered, nothing between two literals,
literals reversed, order follows length, `""` strictly least, `<=` always). Three mutants of
`supersedes` and `tiebreak` break their lemmas.

## Open

`specs/todos/2026-12-24-lemma-blockers-bitwise-simd-map.md`, items 11, 14 and 15.
