# `Authority` laws that cannot be stated yet

**Filed:** 2026-12-25, with `specs/progress/2026-12-25-stdlib-authority-laws.md`.
**Updated:** 2026-12-31, with `specs/progress/2026-12-31-authority-grant-laws.md`, which proved
the name-scope laws, the laws of the layered check and the lattice laws. What is left:

1. **Path scopes on real strings.** `path_within`, `any_within_segs` and `all_paths_within`
   reach `segments`, which calls `string_split`; `any_normal_within` calls `string_slice`;
   `arg_admits` calls `cap_realpath`. None has a meaning in the logic. The list-level core is
   proved (`segs_prefix` is a partial order closed under extension; `clean_segments` leaves no
   `..`). Two ways forward, both a decision about trust:
   - read `string_split` and `string_slice` as unknown functions (no facts; only "the same
     arguments give the same result"). That would let the checker read `path_within` and state
     "path scopes within path scopes admit no more" on the strings as written;
   - `cap_realpath` cannot be read that way: it reads the filesystem, so two calls need not
     agree. And on real paths the law is false (item 2).
2. **`subset(a, b)` and `admits(a, ..)` give `admits(b, ..)`, for path scopes.** False through a
   symbolic link. `launch_init` no longer rests on it: it keeps both layers
   (`specs/progress/2027-01-01-authority-launch-keeps-request.md`). It is proved for name scopes and
   for the capability.
3. **Host scopes.** `host_permits`, `host_matches` and `host_subsumes` parse the packed host spec
   with `string_index_of`, `string_last_index_of`, `string_slice`, `string_split`,
   `string_contains` and `string_to_lowercase`, and `all_chars` counts up to a length. Nothing
   is stated about them.
4. **The scope-list walks: `admits`, `mock_covers`, `subset`.** `admits_in` and `mock_covers`
   end in `arg_admits` (items 1 and 3), and `covered` and `first_outside` in `arg_subsumes`. Not
   stated: a wider scope list admits whatever a narrower one does; `subset` is reflexive and
   transitive. (Reflexivity may be false for a host scope whose spec does not parse; that has
   not been checked.) These are facts about `any` and `all` over a list, whatever the test of
   one entry is, but the checker reads a function only if it reads everything it calls. Two
   ways that do not work:
   - giving the walk its test as a function. It proves, but `lib/tir/auth_rt.ml` treats a call
     of a function value as unknown code, so every function that reaches `Authority.check` was
     framed and wrapped as if it called anything (`test/test_auth_rt.ml` fails);
   - testing every entry first and deciding from a list of verdicts, as the layered check now
     does. For entries that loses the stop at the first entry that admits, and each further
     entry of a path scope costs `cap_realpath` calls.

   What would work: a way to tell the checker "read this call as an unknown function of its
   arguments" for a callee it cannot read. That is sound only for a callee whose answer does not
   change between two calls, so it is a decision about trust for `arg_admits`.
5. **The parser.** `tokenize`, `read_string`, `word_end` and `all_chars` count up to a length
   (`R2:unproved:not-decreasing`: the metric is `n - i`, and the checker tries only the first
   `Int` parameter); `parse_entries` and `parse_items` recurse on a token list returned by a
   callee. Nine entry points (`must`, `check_module`, `frame_layer`, ...) call `panic`.
6. **The native twin.** A native program runs `runtime/march_authority.c`, not the March code
   the laws are about. Nothing ties the two together except the tests.
7. **The cost of the verdict list.** The layered check of the March policy builds one list of
   `Bool` per check and reads it back. The numbers are in
   `specs/progress/2026-12-31-authority-grant-laws.md`. The C twin is not affected.
