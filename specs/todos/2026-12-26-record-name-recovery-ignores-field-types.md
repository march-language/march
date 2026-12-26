# The type printer names a record by its field names alone

**Logged:** 2026-12-26.

## What happens

`Typecheck_types._record_names` maps a sorted list of field names to the
declared record type with those fields, so that an error can say `Point`
and not `{ x : Int, y : Int }`. It does not look at the field types. A
record with the same field names and other field types is printed under the
declared name too.

`derive Relation` makes this visible. `<t>_where(db, pattern)` takes
`{ from : Option(String), to : Option(String) }` for
`type Reach = { from : String, to : String }`, and a refused pattern reads:

```
expected `Reach` but got `{ from : Option(String), too : Option(a) }`.
```

The expected type is the pattern type, not `Reach`.

## What to do

Recover the name only when the field types agree as well: keep the declared
field types next to the name, and compare them (up to the declaration's type
parameters) before printing the name. Then drop the limit noted in
`docs/datalog.md` ("A pattern that is refused is reported against the record
type's name").

## Where

`lib/typecheck/typecheck_types.ml` (`_record_names`, `pp_ty`), and the
declaration sites that fill the table.
