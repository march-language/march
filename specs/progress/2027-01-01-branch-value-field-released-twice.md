# Compiled: a record field that is the value of a branch was released twice

`[P1]` 2027-01-01. Found while moving `forge cap inspect` to March: `forge-march` aborted with `march: local RC underflow` after
it had printed its output, for one input out of twenty.

```march
say(if plain do r.text else "no" end)
r.text ++ r.other
```

The argument is bound to a temporary, which is dropped after the call. One arm is a literal, so the temporary owns its
value. The other arm gave it `r.text` without a reference. The drop freed the string, and `r` released it again.

`Perceus.dup_field_results` exists for this. It runs before the reference counts are placed and binds such a field to a
name, so that it gets an `inc_rc`. It enters what a `let` binds since `2026-10-01-compiled-record-with-projection-sigsegv.md`,
but it passed over the first half of a sequence. A call that is a statement is exactly that:
`ESeq (let t = case .. in say(t), rest)`.

Now it enters it (`dup_field_statement`). The value of a statement is thrown away, so a field on its own tail gets no
reference (that would leak), but everything bound inside is handled as anywhere else.

No release in the corpus of snapshots moved. Tests:

- `test/native/record_branch_field_statement.march`: the shape in seven functions, compiled. It aborted before, in a dev build and with
  `--opt 2`. It also counts that 200 rounds leave nothing alive.
- `test/snapshots/src/record_branch_field_statement.march`: the `inc_rc`, and none where the value is thrown away.

`march --verify-tir` reports this as `rc-balance/over-release`: `a field of it is the arm's result, not dup'd`.
