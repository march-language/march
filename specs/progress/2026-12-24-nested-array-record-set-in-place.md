# A record that holds an array, as a field of another record, is written in place (done 2026-12-24)

Found while making `stdlib/datalog.march` update its store in place.

## What happened

```march
type Store = { cells : NativeIntArr, used : Int }
type Db = { tag : Int, st : Store, other : Store, names : List(Int) }

fn step(db : Db, v : Int) : Db do
  match db do
    { tag: tag, st: st, other: other, names: names } -> { tag: tag, st: push(st, v), other: other, names: names }
  end
end
```

`push` writes `st.cells` with `NativeArray.set_int`. Called in a loop, `step`
copied the whole array on every call: 200,000 steps on a 200,000-cell array
took 23 s. With the store passed by itself the same loop took 0.01 s.

## Cause

`specs/progress/2026-11-20-array-field-set-in-place.md` taught borrow
inference and Perceus one rule: a parameter whose native-array field is read
out and consumed is owned, every field read takes its own reference, and the
record is released before the set. The rule asked whether the field's type
was a native array. Here the field is a record that holds one, so `db` stayed
borrowed, the caller kept it across the call, and `st` had two references when
`push` wrote its array.

## Fix

`Borrow.holds_native_array`: a native array, or a record with such a field at
any depth. `Borrow.owned_in` and `Borrow.consumes_native_array` (which Perceus
uses for `dup_owned_field` and for the early release in
`insert_owned_aggregate_param_drops`) ask that instead. Records only: a
variant or a tuple holding an array keeps the classification it had.

After it, all eight shapes tried (rebuild in place, through a tuple, behind
`Result`, after a read, through a helper that builds the record) run in
0.02 s.

## Tests

`test/test_codegen.ml`: "a record holding an array, as a field: its set
releases the outer record first" (the IR of `book_set` drops the outer record
before it calls `shelf_set`) and "compiled nested array field sets equal the
interpreter".

The TIR snapshots (`test/run_snapshots.exe`) did not change.
