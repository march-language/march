# Datalog: the March engine is within 2x of the OCaml one (done 2026-12-24)

The first port (`stdlib/datalog.march`) was about 18 times slower than
`lib/datalog/datalog.ml`. It kept facts in a persistent `Map` keyed by a
string built from each row. The goal was "within 2x of OCaml".

## Numbers

Compiled with `--opt 2`, one run each, same machine. The OCaml engine is a
native `dune` build.

| Workload | | March before | March now | OCaml |
|---|---|---|---|---|
| Closure of a 500-node chain (125,250 facts), no provenance | evaluate | 4.5 s | 0.23 s | 0.18 s |
| | read `facts`, sorted | about 2 s | 0.12 s | 0.10 s |
| Same, `DlFirst` | evaluate | 4.6 s | 0.29 s | 0.42 s |
| Same, `DlAll` | evaluate | | 0.27 s | 0.41 s |
| Shortest paths, `lattice dist min`, 600 weighted edges (90,300 facts) | evaluate | | 0.52 to 0.61 s | 0.42 to 0.45 s |
| Add one edge to a 400-node chain (401 new facts) | | | 2 to 3 ms | 2 ms |
| Retract the middle edge of that chain (40,000 facts go) | | | 0.40 to 0.49 s | 0.25 to 0.28 s |
| Random graph, 400 nodes, 1,064 facts, `DlFirst` | evaluate | | 7 ms | 4 ms |

The retract is at the edge of the goal (1.5x to 1.9x). Everything else is
under 1.5x, and with provenance on the March engine is the faster one.

## What changed in the engine

1. **Facts are integers in flat arrays.** Symbols and predicate names are
   interned (`DlSyms`). A row is a run of cells in one `NativeIntArr`:
   `[pred, arity, live, derivations, k0, v0, .., link0, ..]`, a constant being
   a kind cell (0 integer, 1 symbol) and a value cell, so integers keep their
   full range. An open-addressing table finds a row; a second one maps
   (column set, key) to the newest row with that key, and each row links to
   the next older one. Derivations are a third array, chained from the row.
2. **Rules are compiled once** (`DlCRule`): variables are slots, constants and
   predicates are integers, and each scan knows its column set.
3. **Writes happen in place.** `NativeArray.set_int` writes in place when the
   array has one owner and copies otherwise. Every function that writes a
   store takes the record apart with a pattern and builds it again. The
   fixpoint carries the store outside the database record.
4. **`facts` sorts integers.** Each symbol in the relation gets its rank by
   text once; rows are then merge-sorted as offsets in an array, comparing
   cells, and decoded after. Symbol id to text is a small binary tree
   (`DlNames`), not a `Map`: a lookup in the `Map` cost about 2,800
   instructions.

## Three things about in-place updates worth knowing

- `{ st with cells: set_int(st.cells, ..) }` copies on every call. Take the
  record apart with `match`.
- `let (st2, r) = f(st)` followed by a write to `st2` copies: the tuple stays
  alive, and with it a second owner, until the end of the block. The same for
  `let? (db2, x) = ..`. `match f(st) do (st2, r) -> ..` does not. Open as
  `specs/todos/2026-12-24-let-tuple-keeps-second-owner.md`.
- A store that is a field of another record (`db.st`) was copied once every
  time it was taken out. That was a compiler limit and is fixed:
  `specs/progress/2026-12-24-nested-array-record-set-in-place.md`.

The interpreter copies on every `set_int`, so interpreted runs of the engine
are for small inputs. The unit tests (30, small) take 10 s interpreted.

## The order of `facts`

The two engines sorted differently where a column mixes integers and symbols:
March put integers first (the order of `min` and `max`), OCaml used its
polymorphic `compare`, which put symbols first. No test saw it, because the
port test sorted both sides again. Now both use one order, integers by value
below symbols by text (`compare_const` in the OCaml engine), and the
transcript has an `ordered:` line per state that is not sorted again. This
changes the order `Datalog.facts` returns in OCaml for such a column.

## Checks

- `forge/test/test_datalog_port.ml`: the two engines agree on all 1,911
  transcript lines; the lemmas are proved.
- `test/stdlib/test_datalog.march`: 30 tests pass interpreted and compiled.
- 13 deliberate breaks of the new code (index key, key comparison, symbol
  tree, round limit, rank order, kind order, merge runs) each fail the port
  test. Three of them passed before the `ordered:` line existed.
- `MARCH_VERIFY_TIR=1` (includes the reference-count balance check) accepts
  the benchmark; the leak trace of a small run shows no live engine object at
  exit.

Not done: the address sanitizer build. This container's clang has no
sanitizer headers.
