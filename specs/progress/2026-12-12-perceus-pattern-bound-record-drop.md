# DONE 2026-12-12: a record bound by a pattern and only read through its fields leaked

From the untriaged leaks-on verifier findings in `specs/todos/2026-10-08-verifier-a4-followups.md`:
`width` (`test/native/record_pattern_partial.march`) and `boxed$own0` / `wrapped$own0`
(`test/native/record_pattern.march`).

```march
fn width(dims : { w : Int, h : Int }, scale : Int) : Int do
  match (dims, scale) do
    ({ w: w }, s) -> w * s
  end
end

fn boxed(b : Box) : String do       -- type Box = Box({ rate : Float, code : Int })
  match b do
    Box({ rate: r }) -> float_to_string(r)
  end
end
```

Compiled, each leaked one record per call: `live_allocs()` rose by 1001 over 1000 calls with
fresh arguments. The same functions written with field reads (`dims.w * scale`,
`Box(r) -> float_to_string(r.rate)`) rose by 1.

## Cause

The arm owns what the pattern binds: `Llvm_case` hands each binder over as an owned
reference (moved out of a unique cell, dup'd from a shared one), which is why Perceus already
drops a binder the arm never uses. A binder that the arm only reads through fields (`$f2.w`)
is used, so that drop does not fire, and an aggregate has no release on its read path. The
scope-end drop for an aggregate read only through fields exists, but only for an `ELet`
binding; a pattern binder is bound by the `ECase` branch.

## Fix

`Perceus_core.insert_rc_expr`, `ECase` branch processing: after the arm's body is processed,
each binder that is an aggregate (or erased, as in the companion `ELet` fix of
`2026-12-12-perceus-erased-field-source-drop.md`), used only as a field source, not live after
the case, not the arm's own result, and owned by the arm gets a release at the end of every
path (`drop_agg_at_tails`). "Owned" means the same as the dead-binder drop uses: the scrutinee
is consumed here (not kept live by the case or by the arm's body), the binder is not a borrowed
field, not moved, and not captured by a closure.

## Tests

- `test_codegen` `tir_verify` "rc: a pattern-bound record read through fields is released":
  `width`, `boxed`, `wrapped` with leaks on report nothing. Red with the new drop disabled.
- `record_pattern`, `record_pattern_partial`, `tuple_destructure_rc` and the loop
  reproduction keep their output and run clean under `MARCH_SANITIZE=1`.
- TIR snapshot goldens: only fresh-name renumbering in `test/snapshots/perceus/`; the
  whole-program metrics for `trmc_modulo_cons` gain 10 `dec`s (the new releases, in stdlib).
