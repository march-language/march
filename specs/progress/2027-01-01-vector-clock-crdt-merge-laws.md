`[P1]` The merge laws of `VectorClock` and the CRDT counters (2027-01-01)

Part C of the `Map` invariant work. Before it: `specs/progress/2027-01-01-merge-with-algebra.md`
(the laws of `Map.merge_with` for any comparator, with conditions) and four checker changes
(`2027-01-01-named-function-values.md`, `-string-at-type-variable.md`,
`-named-functions-in-bodies.md`).

## What is proved

Every law is about one key (one actor), never about equality of maps: two tries with the same
entries can differ in the order inside a bucket. No `@[trusted]`, no `@[assume]`, no admitted
lemma.

**`Map`, String keys with `Map.str_cmp`** (`stdlib/map.march`, 15 lemmas). Two strings neither of
which is less than the other are the same string (`str_eq_same`), so the conditions the generic
laws carry are facts:

- `str_one_match`: in a well-formed map a key is equal to at most one stored key of its hash;
- `str_unbridged`: no stored key is equal to two different strings;
- `str_merge_steps`: every step of a merge into a well-formed map is as `merge_steps` says;
- `str_first_key`: the stored key a found key matches is that key;
- `str_get_after_merge_with(a, b, q, f)`: for well-formed `a` and `b`, any `f`, any `q`,
  `raw_get(merge_with(a, b, f, str_cmp), q, str_cmp) == merge_opt(raw_get(a, q, ..), raw_get(b, q, ..), f)`;
- `str_merge_with_keeps_well_formed(a, b, f)`.

**`VectorClock.merge`** (`stdlib/vector_clock.march`, 12 lemmas), for clocks whose map is well
formed (`VectorClock.well_formed`), slot by slot (`VectorClock.slot(vc, id)`, the lookup `get`
does):

- `merge_keeps_well_formed`, `slot_after_merge`;
- `merge_commutes`, `merge_associative`, `merge_idempotent`;
- `merge_takes_larger`, `merge_dominates`: the count `get` answers (`value_at`) is, after a
  merge, the larger of the two, so not lower than in either clock. Condition: the stored counts
  for that actor are not negative (`counts_at`), because a missing slot reads as 0.
  `merge_keeps_counts` says `merge` keeps that.

**`CRDT.max_merge`** (`stdlib/crdt.march`, 5 lemmas), the join `GCounter.merge` and
`PNCounter.merge` apply to their maps: `max_merge_keeps_ok`, `count_after_max_merge`,
`max_merge_commutes`, `max_merge_associative`, `max_merge_idempotent`.

## What is not proved (bounded)

- **The laws of the two counters are about `CRDT.max_merge`, not about `GCounter.merge` and
  `PNCounter.merge`.** All four types of `CRDT` are named `T`, and the checker cannot tell
  same-named types apart in a predicate (`specs/todos/2027-01-01-same-named-types-in-predicates.md`).
  `GCounter.merge(a, b) == GCounter(max_merge(ma, mb))` is checked by the symbolic lemma
  `GCounter.pointwise_max`; `PNCounter.merge` is `PNCounter(max_merge(pa, pb), max_merge(na, nb))`
  by reading its two lines.
- **Nothing is proved about `new`, `get`, `increment`, `advance`** of `VectorClock` or the
  counters: they call `Map.empty`, `Map.get_or`, `Map.insert`, which have `@[assume]` contracts
  and are never reflected (R9). So "every clock this module builds is well formed and has no
  negative count" is not a theorem; `merge_dominates` carries `counts_at` as a condition and
  `merge_keeps_counts` shows only that `merge` keeps it.
- **`LWWRegister.merge` and `ORSet.merge`**: not attempted
  (`specs/todos/2027-01-01-clock-and-crdt-laws-open.md`).

## Runtime changes

- `Map.int_cmp` and `Map.str_cmp` have parameter types and curry `Map.int_lt` and `Map.str_lt`
  (new, public). Before, both were `fn(a) do fn b -> a < b end` through `Ord`.
- `Math.max_of` (new, public): `max_int` curried. `VectorClock.merge`, `CRDT.GCounter.merge` and
  `CRDT.PNCounter.merge` pass it where they had the lambda `fn va -> fn vb -> Math.max_int(va, vb)`.
- `CRDT.max_merge` (new, public) replaces the private `PNCounter.map_max_merge`, and
  `GCounter.merge` calls it.
- `Map.merge_opt_commutes`, `merge_opt_idempotent`, `merge_opt_associative` are public (they are
  lemmas). The body of `merge_opt_associative` no longer calls `f` with two arguments: a caller
  that passed a curried function got `callback_arity_mismatch`.
- `stdlib/laws/callbacks.laws`: the two operation laws of the comparators name `int_lt` and
  `str_lt`.

Evidence that behaviour and cost did not change: see "Checks".

## Checks

Run on the tree of this commit, unless a line says otherwise.

- `--check --stdlib-source` of `math`, `map`, `vector_clock`, `crdt`, `unrestricted_laws`: every
  obligation proved (29, 672, 18, 12, 611 rows for the file), no skip, none violated.
- `stdlib/lemmas.verified` regenerated: 4063 lemmas, the 4031 from before and 32 new.
- Planted bugs, `test/test_refine_stdlib_list.ml` (group `reflect-stdlib-list`, 219 of 219 pass):
  a String order that is not strict (`<=`) breaks the `str_*` laws and every `VectorClock` law;
  a `merge` that returns its first clock breaks `slot_after_merge`, commutativity and dominance;
  a join that keeps the smaller count breaks dominance; a join that subtracts breaks
  commutativity, idempotence and associativity of the clocks and of `max_merge`; a `max_merge`
  that returns its first map breaks its lookup law and commutativity; a `GCounter.merge` that
  ignores its second counter breaks `pointwise_max`.
- Audit baseline: 4637 enforced (was 4605), 0 inert, 0 unenforced, in every row.
- `scripts/stdlib-law-coverage.py --minimum 50 --check-operations`: passes after the two
  operation laws of the comparators were updated.
- TIR snapshots (`test/run_snapshots.exe`): 76 of 76, no snapshot changed.
- Behaviour: a probe over clocks, both counters and maps with `str_cmp` and `int_cmp` prints the
  same six lines with the old and the new stdlib, interpreted and compiled.
- Benchmark (clock, counter and map merges and lookups, `--opt 2`, same checksums): user time
  over six alternating runs, old stdlib 1.93 s mean (1.81 to 2.01), new 1.92 s mean (1.87 to
  2.00), on a machine that was running other jobs.
- Leak check (`--rc-trace`, `MARCH_TRACE_GC=1`, `scripts/gc-trace-report.py`) of the probe: 625
  events and 200 objects with either stdlib; one object live at exit in both, a string
  allocated in `println`; none from `Map`, the clocks or the counters.
- Reflection status of stdlib functions (`--reflect-report` of every stdlib file): the checker
  change alone changes no row (9770 rows before and after). With the stdlib edits,
  `VectorClock.merge`, `CRDT.GCounter.merge` and `CRDT.PNCounter.merge` go from `no` to
  `reflected`, and the new functions are reflected (`Map.int_lt`, `Map.str_lt`,
  `CRDT.max_merge` and the ghost functions of the laws).
- Refine oracle for the sort-guard change (`2f885e6f` against the commit before it, same stdlib,
  737 fixtures): diagnostics identical, 15289 lines. The lemma manifest was fresh with that
  compiler.

Not run when this was committed: the ordinary suites (compiler, stdlib, eval, codegen) and the
full refinement suite on this tree, and timings on an idle machine. Their results are added by
a later commit.
