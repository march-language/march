`[P2]` The pre-emit key hashes every signature and every type: an edit that adds a function or a type emits every unit (2026-12-26)

Filed with `specs/progress/2026-12-26-emit-skip.md`.

A split dev build leaves a unit out of emission when the object store has a
record under the unit's pre-emit key (`lib/cas/unit_key.ml`). The key hashes,
whole:

- the program without function bodies: every function's name, parameters and
  return type, in order, and every type and extern;
- the emitter's fact tables (constructor info, the kind table, top-level
  function signatures, ...);
- the tables earlier passes leave for emission (borrowed parameters, which
  functions have unwind pads, hot-reload slot names, ...).

So an edit leaves the other units' keys alone only when it changes none of
those. Adding or removing a function, a lambda, a specialisation or a type,
changing a signature, a borrow mode, or whether a function has an unwind pad:
each changes the program digest, and every unit is emitted, as before this
work. The object store still matches the texts that did not change, so clang
runs on the changed units only.

On forgepm: the body edit of `scripts/compile-time-bench.sh` (a literal)
leaves 7 of 8 units out. The type edit (a record gains a field) leaves none
out, under any partition.

What would fix it: trace those tables instead of hashing them, as source
positions are traced already (`lib/tir/emit_trace.ml`). A unit's record then
lists the signatures and types its emission looked up, and holds while those
answer the same.

- The function-keyed tables of `Llvm_ctx.ctx` are read at about 80 sites
  (`top_fns` 32, `top_fn_ret_ty` 11, `unqualified_fns` 9, `hr_names` 7,
  `top_fn_param_tys` 5, `top_fn_nparams` 4, `native_vec_params` 4, ...). Give
  them a table type whose `find_opt` and `mem` record the lookup; the type
  checker then finds every site.
- The type-keyed ones: `ctor_info` 23 sites, `type_params` 10, `k_table` 69
  through `Kind`'s own functions (trace inside `Kind`).
- `Llvm_units.cross_declares` walks `tm_fns` in program order to print the
  declares a unit needs. Sort by name instead, or the order of other units'
  functions stays an input.
- `Clo_flags.table`, `Unwind.fns_with_pads`: one accessor each.
- Negative lookups must be recorded too (a name that was not a top-level
  function and now is).

Measure first how often it would pay: over a week of real edits to forgepm,
how many builds changed the program digest (`MARCH_EMIT_SKIP_DEBUG=<file>`
writes one line per hashed input; `diff` two builds' files).
