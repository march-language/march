# Typed Datalog queries and proofs of typed rows

**Logged:** 2026-12-26. **Status:** done.

## What it is

- `derive Relation for T` writes a second function, `<snake>_where(db, pattern)`.
  The pattern is a record with `T`'s fields, each an `Option`: `Some(v)` fixes
  the column, `None` leaves it open. The answer is a `List(T)`, in the order
  `Datalog.rows` gives.
- `Datalog.select(db, r, cols)` is the function underneath: columns by
  position, as `List(Option(DlConst))`.
- `Datalog.why(db, r, x)` is `explain` of a typed row.

User documentation: `docs/datalog.md` ("Typed queries", "A decision with its
proof"), `specs/lang/interfaces.md` ("derive Relation").

## Where the code is

| Piece | File |
|---|---|
| `select`, `why` | `stdlib/datalog.march`, the typed-relations section |
| `<snake>_where` | `lib/desugar/desugar_derive.ml`, the `"Relation"` arm |
| Tests | `test/stdlib/test_datalog.march` ("typed relations"), `test/test_dl_check.ml` (group `dl_relation`) |

## Decisions

- **No new syntax and no new check.** The pattern is an ordinary record, so
  the typechecker already refuses an unknown field, a missing field and a
  value of the wrong type. A query literal (`~q"reach(a, X)"`) was the other
  option. It needs a second checker and cannot return a typed row without
  knowing the row type at the call, which the record form gets for free.
- **A query fixes columns to values, nothing more.** A join or a comparison
  is a rule, whose head is a relation with its own record type. That keeps
  one place where logic lives (the checked rule text).
- **`select` runs on `query`.** Column `i` left open becomes the variable
  `C000i`, so the bindings `query` returns, sorted by variable name, are in
  column order. No engine code changed. It scans the relation's chain as
  `query` does; an indexed lookup is an optimisation left for when a
  workload needs it.
- **The policy example is a test.** The program in the guide is run
  interpreted and compiled by `test_dl_check.ml`, with its output pinned.

## Known wart

A refused pattern is reported as `expected Reach but got { ... }`. The
expected type is the pattern type, not `Reach`: record types are structural,
and the printer recovers a declared name from the set of field names alone
(`Typecheck_types._record_names`). The notes under the message name the
field at fault. Filed:
`specs/progress/2026-12-26-record-name-recovery-checks-field-types.md`.
