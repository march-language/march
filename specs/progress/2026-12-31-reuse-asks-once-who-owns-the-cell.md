# A reused cell leaked its fields when the parent was dropped first

Found by calling the March parser 3000 times in one process. Fixed 2026-12-31.

```march
Arrow(a, Arrow(b, c)) -> Arrow(a, attach(Arrow(b, c), n))
```

After Perceus the inner arm is `dec_rc t; ... reuse $f4 as Arrow($f8, $f9)`.

## Cause

Codegen asked twice whether `$f4` was shared. At the arm's head the parent `t`
still held it, so the arm counted `$f8` and `$f9` up for the copy it expected to
make. `dec_rc t` then dropped that reference. At the reuse the cell was unique,
so it was written in place, and the cell's own references to its old fields had
no owner. Everything below the cell leaked. The same happened when the parent
was consumed inside a call rather than by a leading `dec_rc`.

The comment in `case_handoff.ml` said the count could not change in between.

## Fix

- `Case_handoff.reuse_is_last_mention`: the arm reaches the reuse in a straight
  line and names the scrutinee nowhere else.
- For such an arm `llvm_case.ml` first runs the leading releases of other
  variables (`Case_handoff.leading_releases`), then reads the count once. Unique:
  the cell is the reuse token. Shared: count the fields up, release the cell,
  and the token is null.
- The reuse emitters (`llvm_emit_alloc.ml`, `EReuse` and `EAllocHole`) write a
  non-null settled token in place and allocate for a null one.
- Running the leading releases first also restores the in-place reuse for the
  common shape above.
- If another thread drops the last other reference between the read and the
  release, the arm's release frees the cell and gives back its field
  references. Those calls are `cold noinline`: inlined, they cost
  `bench/tree_transform.march` 10%.

## Not covered

An arm that names the scrutinee again (a reuse inside a nested `case`, or a
release of a second reference later) still reads the count twice. Of 1,847
reuses in `bench/` and `selfhost/frontend.march` one does, and its other
reference outlives the reuse, so it does not leak.

## Tests

`test/native/reuse_parent_drop_leak_probe.march`: ten legs, 500 calls each. On
the old compiler four of them leak 7 to 10 objects per call; now all are 0. Five
legs keep a second reference to the tree, so an extra release would show.
