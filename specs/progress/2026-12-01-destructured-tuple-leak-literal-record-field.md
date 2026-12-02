`[P1]` A destructured result tuple leaked when the scope ended in a record literal with a literal field: fixed 2026-12-01.

**Symptom.** Found as "`List.fold_left` over a record accumulator that holds a large value
leaks every step's record": the subway-watch replay (`~/code/subway-watch/lib/pilot.march`
before its commit `6e76f99`) peaked at 3.6 GB for two months of data and 594 MB for 25 days on
the v0.8.0 toolchain, against 37 MB for a hand-written loop. The fold was not the cause: a
self-recursive loop carrying the same record leaked identically. The trigger is the step's
shape:

```march
pfn step(run: Run): Run do
  let (d2, v) = observe(run.d)        -- observe returns (Det, Int)
  { d: d2, n: run.n + v, minute: 0 }  -- a literal field
end
```

With 9 windows of 2,000 floats per detector, 10,000 steps peaked at 1.49 GB (`/usr/bin/time -l`);
the same program with `observe` returning `Det` alone stayed at 4 MB. An `--rc-trace` run of
200 steps showed every step's tuple (`observe#10`) allocated and never touched again, holding
the old detector, window and array alive.

**Cause.** Perceus releases a destructured tuple at the end of its scope by rebinding the
scope's value to a temporary (`let $rc = <value> in dec_rc $p; $rc`), which needs the value's
type. `tir_expr_ty` (`lib/tir/perceus_core.ml`) typed a record literal only when every field
was a variable, and a `None` there means "leave the aggregate undropped". A tuple literal
already typed its literal elements; a record literal did not, so `{ d = d2, n = $t3, minute = 0 }`
was "type unknown" and `$p` was never released.

**Fix.** `atom_ty` types a literal atom, and both the tuple and the record case of
`tir_expr_ty` use it. The 1.49 GB program now peaks at 4 MB.

Regression: `test/test_codegen.ml`
`test_destructured_tuple_dropped_before_literal_record_compiled` (2,000 steps through a fold and
a self-recursive loop; the live-object gauge must not grow).

Still open, filed separately: a borrowed parameter that receives a field projected from a
tuple keeps the tuple alive past a self tail call
(`specs/todos/2026-12-01-borrowed-projection-defeats-tail-call.md`).
