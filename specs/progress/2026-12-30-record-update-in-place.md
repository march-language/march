# `{ r with .. }` writes a dying record in place; string matches switch on length

Found by timing the March token filter (`selfhost/filter.march`), whose 18-field
state is updated several times per token.

## Record update

`EUpdate` had no reuse case: it always allocated, copied every kept field with an
`inc_rc` for each heap one, and the release of the base then undid all of that.

- `Borrow.owned_in`: the base of an `EUpdate` is an owning use, so a function that
  updates its parameter releases it itself. Not when the base's type is unknown (a
  `TVar`): Perceus releases no `TVar` parameter, so the first version of this leaked
  the record on every call (`test/native/record_unknown_release_probe.march`).
- `Drop.update_in_place`: an update followed by the release of its base becomes a
  call of a synthesized `__upd$<record>$$<fields>(base, values)`. That function tests
  the count (acquire load, as `EReuse` does). At 1 it swaps the fields in the cell
  and drops the old values; otherwise it copies and releases the base. Releases and
  cell-building bindings may stand between the two; an `inc_rc` of something bound
  before the update may not, since that value may be borrowed from the base.
- Left to the copy: a record of unknown shape, a field typed by a variable or holding
  an unboxed aggregate, a base that is also one of the new values, and the JS target
  (which does not run `Drop`).
- Switch: `--disable-pass update-in-place`.

Not covered: `{ r with lanes: set_int(r.lanes, i, v) }` still copies the array
(specs/todos/2026-11-20-record-update-array-field-copies.md): the record holds the
array while the set runs.

## String match

`Llvm_case` emitted `march_string_lit_static` + `march_string_eq` per arm. It now
emits a `switch` on the length and compares literals of up to 32 bytes as integer
constants.

## The filter

`filter.march` no longer returns `(token, state)` pairs: the token read is the
state's `cur`. Its bracket arms are written one by one, because the body of an
`A | B` arm is a closure built before the match, which held the state a second time.

`stdlib/cluster_node.march` (187 KB, 28,003 tokens), best of 30 or more, `--opt 2`:

| | before | after | OCaml |
|---|---|---|---|
| lex | 9 to 10 ms | 5.8 ms | 6 ms |
| lex + filter | 48 to 50 ms | 15.3 ms | 8 ms |

## Tests

`test/native/record_update_in_place.march`, `test/native/string_match_lengths.march`,
two cases in `test/test_codegen.ml`, and the `record_update` TIR snapshot.
