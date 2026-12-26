# The type printer names a record only when its field types agree

**Landed:** 2026-12-26.

`Typecheck_types._record_names` maps a sorted list of field names to the
declared record type with those fields. The printer used the name for any
record with those field names, whatever the types. A refused
`derive Relation` pattern was reported as ``expected `Reach` ``, although a
pattern's fields are `Option`s and it is not a `Reach`.

The table now also keeps the declared field types (`rn_shapes`, one entry for
each declaration under the same bare name), and `recover_record_name` returns
the name only if one of them agrees with the record being printed. Only a
certain contradiction counts as disagreement: two different base types, a
tuple against an arrow, a declared record against a base type. A type
parameter, an unsolved variable and a name that may be an alias agree with
anything, so no message lost a name it had a right to.

The message is now:

```
expected `{ from : Option(String), to : Option(String) }` but got `{ from : Option(String), too : Option(a) }`
```

Pinned by the refused-pattern cases in `test/test_dl_check.ml` and by the
`test/errors/` corpus.
