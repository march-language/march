# `[P1]` Compiled: `fn _ -> ...` called with no argument released a garbage register (2026-12-22)

Found under AddressSanitizer while testing handler unwinding.

```march
Task.async(fn _ -> 41 + 1)
```

Compiled, this aborted on every run: `local RC underflow`, sometimes SIGFPE or SIGSEGV. No
sanitizer needed.

## Cause

Two things together.

1. **The call passes less than the lambda declares.** `() -> T` is the type of `fn -> e` and of
   `fn _ -> e`. The apply function of the first takes only `$clo`; that of the second also takes
   a parameter. The typechecker accepts `f()` for either, and codegen passed `$clo` alone.
2. **Unit was counted as a heap aggregate.** The typechecker's unit is `TTuple []`, and
   `Kind.needs_rc_of` and `Perceus_core.is_aggregate_ty` answered true for every `TTuple _`. So
   `Perceus.insert_dead_apply_param_drops` released the unset parameter at entry.

The first cause reaches further than the todo said. A lambda generalised by a `let`
(`let k = fn _ -> 2`) or returned from a generic function keeps an erased (`TVar`) parameter,
which must be released, because another call may pass it a heap value. A named function used as a thunk
(`Task.async(always)` with `fn always(_x)`) has the same through its `$clo_wrap`. And a lambda that
uses its parameter (`fn x -> [x]`) stored the register. Skipping unit in the drop passes fixes none
of these.

## Fixed

- `Kind.needs_rc_of` and `Perceus_core.is_aggregate_ty` answer false for `TTuple []`. Every
  "needs a release" decision in `lib/tir` goes through one of the two (Perceus, Drop, the
  scrutinee and field-dup passes, the verifier), so unit in a parameter, tuple, record, list or
  actor message is covered. `Kind.borrowable_of` was already false for tuples.
- A call always passes the parameter. `Known_call.direct_app`, shared with `Hof_spec`, adds unit
  to a direct call of a one-parameter apply function. An indirect call (`Llvm_emit_call.unit_arg`)
  passes unit whenever the source call has no argument, since the closure's arity is not known
  there; `fn -> e` ignores the extra register. `march_call` in the FFI does the same for
  `nargs == 0`. The C runtime's own callers (task trampolines, `try_call`, `try_finally`,
  monitors) already passed a word.
- `--verify-tir` reported the short direct calls ("passes 1 argument(s); it takes 2"); it no
  longer does.
- The interpreter stopped `f()` on a one-parameter closure with "arity mismatch: expected 1 args,
  got 0". It binds the parameter to `()` now. The static check still rejects a direct
  `let f = fn _ -> 1` then `f()`.

The WASM targets keep the old indirect call: `call_indirect` checks the signature, so passing a
word to `fn -> e` would trap there. A one-parameter thunk called indirectly traps on WASM instead
of reading garbage, as before. Read from the emitted IR; no WASM program was run.

## Not covered

- A missing argument that is not unit still reaches an apply function when a two-parameter lambda
  sits in a list or constructor typed `Int -> Int -> Int` and is applied one argument at a time:
  `Op(fn (a, b) -> a + b)` then `f(1)` typechecks, is an arity error interpreted and SIGSEGV
  compiled. That is `specs/todos/2026-10-12-function-arity-not-in-types.md` (arity is not in the
  type), and unit cannot stand in for the argument.
- A capturing lambda that ignores a heap or erased parameter leaks its captures on every call:
  `specs/progress/2026-12-22-ignored-param-leaks-captures.md`. Older than this fix.
- `f(())` on a `fn -> e` value runs compiled and is an arity error interpreted.

## Tests

`test/native/unit_lambda_param` (compiled and interpreted; also in the sanitize gate): aborts on
its first line without the fix. `rc: a unit lambda parameter is not released` in
`test/test_codegen.ml`: no RC operation on a unit value after Perceus, every direct call
saturated, an indirect `f()` passes unit. The truth table in `test/test_kind.ml` listed
`TTuple []` as counted; that row now says it is not.

## Effect on emitted IR

640 of 646 corpus programs change. All of them contain the generic `println`, which matches on
`Result((), CapError)` and released the `()` out of `Ok` on every call; that release is gone, and
with it the unit part of drop helpers (`__drop$Option_T0_` disappears in favour of a plain
decrement). 104 programs also pass the unit word at an indirect zero-argument call. No new
retain appears. One program (`bench_native_array_chains`) inlines more, since bodies shrank.
`bench/list_ops` and `bench/par_fib` at `--opt 2` run in the same time as before.

Checked with the cleanup pads of `handler_unwind`, `kill_shapes` and `kill_replies`, in both
modes that emit pads and under AddressSanitizer: a unit or a passed unit word is never owed by a
frame.
