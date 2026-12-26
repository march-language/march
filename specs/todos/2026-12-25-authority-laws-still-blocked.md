# `Authority` laws that cannot be stated yet

**Filed:** 2026-12-25, with `specs/progress/2026-12-25-stdlib-authority-laws.md`.

After that change the refinement checker reads 35 of `stdlib/authority.march`'s functions
(`march --check --reflect-report stdlib/authority.march`). The laws below are the ones that
matter most for a capability check and are still out of reach. None needs a change to
`Authority` itself.

1. **The grant checks on real scopes.** `admits`, `arg_admits`, `any_normal_within`,
   `any_within_segs`, `path_within`, `subset`, `covered` and `arg_subsumes` all reach
   `string_starts_with`, `string_slice`, `string_split` or `cap_realpath`, which have no meaning
   in the logic. So these are not stated:
   - a wider scope list admits whatever a narrower one does (`admits` is monotone in its scopes);
   - `subset(a, b)` and `admits(a, ..)` together give `admits(b, ..)`;
   - `subset` is reflexive and transitive.

   What is proved instead is the list-level core: `segs_prefix` is a partial order that is
   closed under extension, and `clean_segments` leaves no `..`. A model of
   `string_starts_with` (prefix as an uninterpreted relation with reflexivity and transitivity
   would be enough for the monotonicity laws) is the missing piece.
2. **The lattice.** `kind_chain` and `kind_subsumes` recurse through `lattice_parent` on a
   `String`, so there is no `Int` metric (`R2:unproved:no-int-parameter`), and `@[decreases]`
   may not call a function, so a depth function cannot be the metric. `lattice_parent` is also a
   `match` on string literals, which a predicate cannot use
   (`specs/todos/2026-12-25-refine-nested-pattern-not-encoded.md`). Not stated: the parent chain
   of every kind ends within three steps (no cycle in the generated table), `kind_subsumes` is a
   partial order, and `has_text(kind_chain(k), p) == kind_subsumes(p, k)` (the run-time check and
   the launch check agree on the lattice).
3. **The layered check.** `first_refusal`, `mock_in`, `mock_covers` and `grant_refusal` call
   `arg_admits`/`admits` (item 1). Not stated: a mock layer never refuses, a layer that does not
   admit an operation refuses it whatever lies outside it, and `check_layers` on
   `drop_mocks(layers)` refuses whatever `check_layers` on `layers` refuses outside a mock.
4. **The parser.** `tokenize`, `read_string`, `word_end` and `all_chars` count up to a length
   (`R2:unproved:not-decreasing`: the metric is `n - i`, and the checker tries only the first
   `Int` parameter); `parse_entries` and `parse_items` recurse on a token list returned by a
   callee. Nine entry points (`must`, `check_module`, `frame_layer`, ...) call `panic`, which a
   sibling change to the checker addresses.
