# The "declared with N type parameters" note no longer depends on how the record prints

**Landed:** 2026-12-27.

`type SessionOps(m) = { emit : (Int, m) -> Int }` used as a bare `SessionOps`
never unifies with a record. The mismatch carries a note that says the type
is declared with a parameter and used with none.

The note was only looked for when both sides printed the same name. Since the
printer names a record only when its field types agree with the declaration
(`2026-12-26-record-name-recovery-checks-field-types.md`), a record with a
contradicting field prints structurally, and the note was lost.
`error_improvements` case 34 (`test_parameterised_type_arity_note`) failed on
`main` from that merge on.

`report_type_mismatch` (`lib/typecheck/typecheck_unify.ml`) now decides from the
types: one side is the bare constructor of a parameterised record, the other is
a record with the same field names. The test covers a record whose field
contradicts the declaration and one whose field agrees with it.
