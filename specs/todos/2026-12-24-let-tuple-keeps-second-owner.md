# `let (a, b) = f(..)` keeps the tuple alive, so a write to `a` copies

```march
fn step2(s : Store, v : Int) : (Store, Int) do (push(s, v), v) end

-- copies the array on every round: 200,000 rounds take 11 s
let (s1, r) = step2(s, i)
loop(push(s1, r), i + 2, n)

-- in place: 0.01 s
match step2(s, i) do
  (s1, r) -> loop(push(s1, r), i + 2, n)
end
```

`push` writes an array inside `s1` with `NativeArray.set_int`, which writes in
place only when the array has one owner. With `let`, the tuple that `step2`
returned is still alive when `push` runs, so `s1` has two owners. `let? (a, b)
= ..` behaves the same. `match` releases the tuple first.

`stdlib/datalog.march` works around it with `match` at every such site (see
the comment on `DlStore`).

Where to look: how a tuple pattern in a `let` is lowered compared with a
`match` arm, and where Perceus puts the release of the tuple
(`lib/tir/perceus_core.ml`, `dup_owned_field`). The fix for a record field
(`specs/progress/2026-12-24-nested-array-record-set-in-place.md`) asks whether
the continuation consumes a native array; a tuple component is the same case.

Done when the `let` form runs as fast as the `match` form, with a codegen test
next to "a record's array field set releases the record first".
