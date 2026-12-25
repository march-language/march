# Verified laws for `Authority`, the capability path and grant checks

**Done:** 2026-12-25.

`stdlib/authority.march` decides whether a grant covers a request. It had two lemmas, both
`@[symbolic]`. It now has 27 more, all proved by the refinement checker and listed in
`stdlib/lemmas.verified`. Nothing changes at run time.

## The laws

**Path prefix (`segs_prefix`, the "within" test on path segments).**

| Lemma | Guarantee | A slip it catches |
|---|---|---|
| `segs_prefix_reflexive` | a scope admits itself | a strict prefix test |
| `segs_prefix_transitive` | when `b` is within `a`, every path within `b` is within `a`: a narrower scope never admits more | `\|\|` for `&&` between the steps |
| `segs_prefix_antisymmetric` | two scopes that admit each other are equal | segment names not compared |
| `segs_prefix_not_longer` | a scope never admits a shorter path | a parent directory admitted (`Nil -> true`) |
| `segs_prefix_append` | everything under an admitted path is admitted | a test that needs equal length |

**Normalization (`fold_segments`, and `clean_segments`, the list-level core of `segments`).**

| Lemma | Guarantee |
|---|---|
| `fold_segments_clean`, `clean_segments_clean` | no `..`, `.` or empty segment survives, so a path cannot climb out of its scope by naming a parent |
| `fold_segments_of_clean` | on clean segments the fold only reverses |
| `clean_segments_idempotent` | normalizing a normalized path changes nothing |

**The list helpers every scope walk uses.** `rev_rev` (`rev` onto an accumulator twice is
`append`), `append_cons`, `append_nil`, `rev_involutive`, `has_text_rev` (`rev` neither adds nor
loses an element), `drop_last_empty_drops_one` (a host scope's path loses exactly the one empty
part a final `/` leaves).

**Method lists (`methods(...)` of a host scope).** `all_member_weaken`, `all_member_reflexive`,
`all_member_has`, `all_member_transitive`: the "methods a subset" test of `host_subsumes` is a
preorder and a wider list admits more. `bad_method_sound` and `bad_method_complete`: the method
`bad_method` reports is in the list and not one a scope can name, and when it reports none every
method is allowed.

**Scope sorts.** `scope_sorts_disjoint`: no capability takes two of path, host and name scopes.

**Layers.** `has_layer_is_layer_in` (`enter_grant` and `frame_in_force` identify a frame the same
way), `top_frame_in_force` (a frame `enter_fn` finds on top is in force for the other two),
`same_frame_same_sort`, `drop_mocks_keeps_limits` (`check_unmocked` removes every mock layer and
keeps every other limit) and `drop_mocks_idempotent`.

## Refactor, with behaviour unchanged

The checker could read 23 of the file's functions; it now reads 35.

- `member` is renamed `has_text`. `member` is a reserved name in predicates (the set
  vocabulary), so the checker refused to read it (`R11`) and every function that called it.
- `segments` calls a new `clean_segments(parts)`, so the laws are about the code that runs and
  not about `string_split`.
- `top_is_frame`, `has_layer`, `layer_in`, `drop_mocks` and `drop_last_empty` match with flat
  patterns and call three new helpers (`same_frame`, `is_mock_layer`, `is_mock`); the list of HTTP
  methods moved into `scope_methods()`. See
  `specs/todos/2026-12-25-refine-nested-pattern-not-encoded.md`.
- No existing line moved: the new functions are at the end of the module, because panic sites
  carry line numbers.

A scratch program (51 lines of output: `parse` on path, host and name scopes, `subset`, `admits`
with `..` and relative targets, `has_layer`, `check_layers`, `check` under a function frame,
`check_unmocked`) prints the same text against the old and the new stdlib, interpreted and
compiled with `--opt 2`.

## Effect on the lowered code (TIR snapshots)

Ten post-Perceus goldens moved by renumbering only: `drop_last_empty` now compares with
`last == ""` where it matched the literal `""`, which adds one `$rc_` temporary before the code
those snapshots print, so every later number shifts by one. The four `auth_*` goldens are among
them and show no other change.

The metrics golden of `trmc_modulo_cons` (whole-module counts, Authority included) moved:

| Count (post-Perceus) | Before | After | Where |
|---|---|---|---|
| functions | 167 | 173 | the five new helpers, plus `drop_mocks$dps` |
| allocation sites | 267 | 268 | `drop_mocks` 3 -> 2, and its new `$dps` twin has 2 |
| `inc` | 70 | 69 | `drop_mocks` no longer retains its list |
| `dec` | 1363 | 1365 | sites moved between functions; `drop_mocks$dps` +6, `drop_last_empty` +1, `drop_mocks` -1, the layer walks -4 net |

`drop_mocks` with one flat arm is now a tail-recursion-modulo-cons loop (it was not transformed
with the nested pattern), so it runs in constant stack. `top_is_frame`, `has_layer` and
`layer_in` have the same RC operations as before; the comparison now sits in `same_frame`, which
the driver's inliner removes (no `same_frame` call is left in the final TIR of
`test/snapshots/src/auth_frame.march`). The check path (`check_layers`, `first_refusal`,
`admits_in`, `arg_admits`) is unchanged apart from the rename.

## Tests

`test/test_refine_stdlib_list.ml`, group `reflect-stdlib-list`: 15 `order_mutation` cases
(`authority_mutation_tests`), each one source line replaced by a plausible bug that must stop the
named lemma from proving, and the 27 names in the manifest admission list.

## Not done

Filed as `specs/todos/2026-12-25-authority-laws-still-blocked.md` (the checks on real scopes,
the lattice, the layered check and the parser), with two checker limits found on the way:
`specs/todos/2026-12-25-refine-string-cons-in-predicate.md` and
`specs/todos/2026-12-25-refine-nested-pattern-not-encoded.md`.
