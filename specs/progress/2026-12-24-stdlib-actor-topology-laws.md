# Laws for cluster membership, placement and supervision (2026-12-24)

## Why

The modules under the actor runtime decide who is alive, which node serves a role and which
child to restart. Their pure decision functions are small, and a wrong comparison in one of
them gives a split view or a role offered twice. A lemma can state what each must guarantee.

## What

### `stdlib/membership.march`

`supersedes` compared (creation, incarnation, severity) and then two strings. The numeric part
is now a private function `key_cmp(b, a)` returning 1, 0 or -1, and `supersedes` calls it and
keeps the string tiebreak. Same result as before. String order is not in the logic, so the laws
are about `key_cmp`:

- `key_cmp_reflexive`, `key_cmp_antisymmetric`, `key_cmp_transitive`,
  `key_cmp_strict_transitive`: a total preorder, so the maximum `observe` keeps does not depend
  on arrival order.
- `refutation_wins`: Alive at incarnation `i + 1` is ahead of Suspect and Dead at `i`.
- `severity_breaks_ties`: at one incarnation, Dead is ahead of Suspect, Suspect ahead of Alive.
- `stale_alive_loses`: an Alive at an older or equal incarnation never undoes a verdict.
- `restart_outranks`: a higher creation is ahead of any status and incarnation of the previous
  life.
- `verdict_same_creation`: a verdict built with `with_status` at a higher incarnation is ahead
  of the member it was built from.

### `stdlib/global_registry.march`

`earliest_stamp` merges the `retired_at` stamps of two copies of one tombstone:
`earliest_stamp_commutes`, `earliest_stamp_associates`, `earliest_stamp_idempotent`,
`earliest_stamp_unstamped` (0 is the identity), `earliest_stamp_never_later` (a set stamp is
never cleared and never moves later).

### `stdlib/topology.march`

Eight public laws about `may_open` and `settled`, the rule that holds a node back from opening
a ranked role:

- Safety: `may_open_waits_for_sync`, `may_open_waits_after_rejoin`.
- Liveness: `may_open_unranked`, `may_open_fills_shortfall`, `may_open_after_settle`.
- Monotone: `may_open_stays` and `settled_stays` (in time), `may_open_fewer_others`.

### `stdlib/dist_supervisor.march`

`find_child_go_in_range` and `find_child_in_range`: the index `find_child_by_ref` returns is a
position in the list it searched. Stated through a ghost `found_index`.

### `stdlib/cluster_load.march`

`wire_keeps_scores` (with helpers `nth_or_head`, `nth_or_tail`, `wire_positions`): a load
decoded from the five-element wire list gives the CPU and memory scores of the values at the
positions `to_ints` writes them.

## Tests

`test/test_refine_stdlib_list.ml`: 8 mutants in `impl_mutation_tests` (an older creation that
wins, Suspect level with Alive, a later stamp taken, a stamp cleared, a rejoined node opening a
filled role, an unsynced node opening at once, a find index that does not advance, a field
decoded from the wrong position), each of which breaks its lemma. The manifest admission test
lists the 28 new lemmas.

## Not proved

See `specs/todos/2026-12-24-lemma-blockers-bitwise-simd-map.md`, items 11 to 13.
