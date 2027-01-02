`[P1]` The clocks and count maps the API builds satisfy the conditions of the merge laws (2027-01-01)

Part A of the CRDT laws. Before it: `specs/progress/2027-01-01-vector-clock-crdt-merge-laws.md`,
whose laws hold under `well_formed` and `counts_at` and said nothing about which clocks satisfy
them.

## What is proved

No `@[trusted]`, no new `@[assume]`, no admitted lemma, no checker change.

**`Map`, String keys** (`stdlib/map.march`, 6 lemmas): `raw_empty_is`, `str_empty_well_formed`,
`str_get_empty` (the empty map is well formed and holds nothing), `str_insert_keeps_well_formed`,
`str_get_after_insert`, `str_get_after_insert_other`. The generic insert laws with their
conditions (`one_match`, `path_valid`, `unbridged`, `cmp_eq(key, key)`) discharged for
`Map.str_cmp`.

**`VectorClock`** (`stdlib/vector_clock.march`, 21 lemmas, 9 of them private steps):

- `new_well_formed`, `new_has_no_slot`: the new clock is well formed, has no slot, reads 0 for
  every actor and holds no negative count.
- `get_reads_slot`: `get(vc, id) == value_at(vc, id)`.
- `increment_keeps_well_formed`, `value_after_increment` (the actor's slot becomes
  `Some(value_at + 1)`), `slot_after_increment_other` (no other slot changes),
  `increment_keeps_counts`.
- `advance_keeps_well_formed`, `value_after_advance` (the count becomes
  `max_int(old, ts)`), `slot_after_advance_other`, `advance_keeps_counts`.

With `merge_keeps_well_formed` and `merge_keeps_counts` from before, every function that makes
a clock keeps both conditions, and `new` establishes them.

**`CRDT` count maps** (`stdlib/crdt.march`, 9 lemmas): `empty_counts`, `add_count_keeps_ok`,
`count_after_add`, `count_after_add_other`, `add_count_keeps_count_ok` (for `n >= 0`, which is
all the counters pass: `GCounter.add` returns the counter unchanged for a negative `n`),
`max_merge_takes_larger`.

## What is not proved (bounded)

- **The statements are about the maps inside the counters, not about `GCounter.T` and
  `PNCounter.T`.** That needs the checker to tell the four types named `T` apart (part B,
  `specs/todos/2027-01-01-same-named-types-in-predicates.md`).
- **"Every clock a program holds" is not one theorem.** There is a law for `new` and one per
  operation. `VectorClock` is a public type with a public constructor, so
  `VectorClock(some_map)` can hold any map; the laws keep their conditions for that reason.
- **`Map`'s `@[assume]` contracts are untouched** (route 1 of the task). `get`'s contract
  `is_Some(_) == member(key, keys(m))` is true only of a well-formed map, and `get` takes any
  `Map`: proving it needs either an invariant attached to the type `Map` (no such feature) or a
  precondition on `get` that every caller in every program would have to discharge. `insert`
  and `empty` could be proved against a `keys` measure without the invariant (as `Set`'s were),
  but the clocks also need `get`, so the clocks call the raw functions (route 2).
- **`ORSet`** still calls `Map.empty`, `Map.get` and `Map.insert` (part D).
- `VectorClock.compare` and `sum` are not reflected (folds with lambdas).

## Runtime changes

- `Map.raw_empty()` and `Map.raw_get_or(m, key, default, cmp)` (new, `@[stdlib_internal]`): the
  code of `empty` and `get_or`. `Map.empty`, `get`, `get_or` and `insert` are unchanged.
- `VectorClock.new`, `get`, `increment`, `advance` call `Map.raw_empty`, `raw_get_or`,
  `raw_insert` where they called `Map.empty`, `get_or`, `insert` (the same code, one call
  less).
- `CRDT.add_count` (new, public) replaces the two lines `GCounter.increment` and `GCounter.add`
  had inline and the private `PNCounter.map_inc`. `GCounter.new` and `PNCounter.new` call
  `Map.raw_empty`.
- `UnrestrictedLaws.clock_missing_zero` (a symbolic lemma) names `Map.raw_get` where it named
  `Map.get`.

## Checks

Run on the tree of this commit, unless a line says otherwise. z3 4.16.0.

- `--check --stdlib-source` of each module as the entry: `map` 678 rows proved (672 before),
  `vector_clock` 42 (18), `crdt` 25 (12), `math` 29, `unrestricted_laws` 611; no skip, none
  violated, no "Refinements were not checked".
- `stdlib/lemmas.verified` regenerated: 4099 lemmas, the 4063 from before and 36 new;
  `scripts/gen-lemma-manifest.sh --check` fresh.
- Planted bugs, `test/test_refine_stdlib_list.ml` (group `reflect-stdlib-list`, 236 of 236):
  17 new cases. A String order that is not strict loses the inserted key
  (`str_get_after_insert`, `value_after_increment`, `value_after_advance`, `count_after_add`).
  An order that takes two strings of one length as equal breaks `str_insert_keeps_well_formed`,
  `str_get_after_insert_other` and every "keeps well formed" and frame law of the clocks and
  `add_count`. An empty map that is not the empty trie; a new clock with a slot; a `get` that
  reads a missing slot as 1; an increment that counts down, and one that writes another
  actor's slot; an advance that lowers a slot, and one that writes another actor's slot; an
  `add_count` that subtracts, and one that forgets the other actors; a join that keeps the
  smaller count. (A first version expected the non-strict order to break the "keeps well
  formed" laws too. It does not: with `<=` no two keys are ever equal, and those laws stay
  true. The test failed and was split in two.)
- Behaviour: a probe over clocks, both counters, the register and the set prints the same ten
  lines with the old and the new stdlib, interpreted and compiled.
- Benchmark (600,000 steps each of clock increment/advance/merge/get and counter
  increment/add/decrement/merge, `--opt 2`, same checksums): user time over six alternating
  runs, old stdlib 6.29 s mean (5.95 to 6.55), new 6.24 s mean (5.93 to 6.46), on a machine
  running other jobs.
- Leak check (`--rc-trace`, `MARCH_TRACE_GC=1`, `scripts/gc-trace-report.py`) of the probe:
  3521 events and 708 objects with either stdlib; one object live at exit in both, a string
  allocated in `println`.
- `--check` time (private HOME, fresh cwd, three runs, on a machine running other jobs): a
  trivial program 6.3 s before and after; a program that builds a `Map` 8.9 to 9.1 s before,
  8.9 to 9.5 s after; a program that uses a `GCounter` and a `VectorClock` 9.1 to 9.7 s
  before, 9.9 to 10.5 s after (their functions are now read by the checker).
- Ordinary suites: `stdlib` 970 of 971 (the one failure, "MARCH_SANITIZE binary exits 0",
  cannot build here: this machine's clang has no `sanitizer/common_interface_defs.h`),
  `stdlib_march` 106 of 106, `eval` 325 of 325.
- Audit baseline regenerated: 4673 enforced (was 4637) in every "(user + stdlib)" row, 0 inert,
  0 unenforced.
- TIR snapshots (`test/run_snapshots.exe`): 76 of 76, none changed. `scripts/check-docs.sh` passes.

Not finished when this was committed: `codegen` (stopped by the runner's 2400 s limit on a
loaded machine, no failure before that) and `compiler` (two `handle types` cases died of
memory: the compiler scans `.march` files near a test's temp source, and this session's scratch
directory, with whole copies of the repository, sits under `/tmp`). Not run: `errors`,
`test_reports`, the full refinement suite, and the refine and IR oracles for this part (it
has no checker change). They are run on a later tree of this branch.
