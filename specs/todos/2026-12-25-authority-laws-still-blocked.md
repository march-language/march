# `Authority` laws that cannot be stated yet

**Filed:** 2026-12-25, with `specs/progress/2026-12-25-stdlib-authority-laws.md`.
**Updated:** 2026-12-31 (`specs/progress/2026-12-31-authority-grant-laws.md`: name scopes, the
layered check, the lattice) and 2027-01-01
(`specs/progress/2027-01-01-authority-path-host-walk-laws.md`: path scopes, host scopes, `admits`,
`subset`, and the layered check over the decision of `admits`). What is left:

1. **The resolution step.** `admits_in`, `real_scopes` and `real_dirs` call `cap_realpath`, which
   reads the filesystem and has no meaning in the logic. The laws are about the decision
   (`admits_pure`) for any strings; that the resolution step hands it the right strings is 30
   lines of code with no proof.
2. **`dir_form` and `host_key` are unknown functions in the proofs.** That a prefix test on
   directory forms is whole-segment comparison, and that a prefix test on reversed hosts is the
   suffix test, is tested and not proved. Both need facts about `++`, `string_reverse` and bytes
   that the checker does not have. A byte-level definition with `string_byte_at` is the way in.
3. **The parser.** `tokenize`, `read_string` and `word_end` count up to a length
   (`R2:unproved:not-decreasing`); `parse_entries` and `parse_items` recurse on a token list
   returned by a callee. Nine entry points (`must`, `check_module`, `frame_layer`, ...) call
   `panic`. The host parser (`parse_host_pattern`, `host_decl`, `all_chars`) is read since
   2027-01-01, and nothing is stated about what it accepts. Not stated either: that `scope_arg`
   builds a well-formed `HostAt` (`arg_wf`), which is what ties the laws to what `parse` returns.
4. **Well-formedness.** `scope_monotone`, `subset_admits` and `subset_reflexive` hold for
   well-formed scopes only:
   `specs/todos/2027-01-01-authority-hostat-fields-can-disagree-with-spec.md`.
5. **Host scope options.** `subset` compares `no_redirects` and `methods(...)`; `admits` does not
   read them (the HTTP client does). No law joins them to a check.
6. **The native twin.** A native program runs `runtime/march_authority.c`, not the March code
   the laws are about. Nothing ties the two together except the tests.
7. **The cost of the March policy.** The layered check builds one list of `Bool` per check, and a
   path check builds the resolved scope list. The numbers are in the two progress notes of
   2026-12-31 and 2027-01-01. The C twin is not affected.
