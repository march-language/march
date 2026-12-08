# A `__try_call*` thunk releases its captures (2026-12-07)

## Symptom

forgepm moved its queries onto depot's actor `Pool`. A linux/arm64 `--release` build under `wrk`
grew about 120 B of RSS per pooled request. `live_allocs()` read from a handler grew by exactly one
object per `Pool.with_conn`, and by none for `Pool.checkout` plus `Pool.checkin` alone.

## Cause

`Pool.with_conn(pool, callback)` runs `__try_call_val(fn _ -> callback(conn))`. The thunk captures
`callback` and `conn`. Perceus gave its environment a reference to each: the last use of an owned
value moves in, and a borrowed one (here `conn`) gets an `inc_rc` at the `alloc $Clo_…`.

`Drop.owning_apply_fns` decides whether freeing a closure's environment also releases its
captures. It reused `Borrow.closure_escapes`, which says a closure passed to `__try_call*` does not
escape. That answer is right for the borrow fixpoint (it is what keeps `conn` borrowed in
`Depot.Transaction.run`), but it made the thunk's environment non-owning. The thunk's apply
function then freed the environment without releasing `callback` or `conn`: one leaked closure
and one leaked reference to the connection per call. Non-owning is correct only for closures whose
captures nobody counted, the join points `opt.join-points` mints after Perceus. A try-call thunk is
always a lambda from the source, built before Perceus.

## Fix

`Drop.passed_to_try_call`: an allocation site whose closure is handed to `__try_call*` counts as
transferring ownership in `owning_apply_fns`. The apply function now ends in the usual
`march_decrc_freed($clo)` / release-captures tail.

That tail placement alone broke a caught panic. The release sits after the body's last read of a
capture, so when the body has work after a call that panics, the panic skips it and the
environment stays allocated: CI's `cap_runtime_slot` `fast_paths_no_leak` (a thunk whose body is
wrapped in authority-frame `cap_restore`s around a panicking call) leaked one environment per
caught panic in jit and compiled modes. So a try-call thunk's apply function
(`Drop.try_thunk_apply_fns`) gets an eager release instead, unless its body is a bare tail call:
it takes its own reference to each capture (`inc_rc`) while it still holds the environment,
releases the environment at the splice point, and drops its references at every tail. A bare
tail call keeps the tail placement, which already puts the release in front of the call. With the
eager release a caught panic leaks only the frame's references to the captures, as any caught
panic leaks what its frame owned.

## Test

`test/native/try_call_thunk_captures_freed.march` checks `live_allocs()` over 1000 calls for a
capturing callback, a borrowed heap capture with a heap result (the `Pool.with_conn` shape), a
callback that is called again after the guard, and a callback that panics. Each leaked 1000–2000
objects before the fix. A fifth case, work after a caught panic (an immortal literal capture, so
only the environment can leak), guards the eager release; the tail-only version of the fix leaked
1000 there.

## Not covered

A panic message built at run time (`panic("x " ++ s)`) leaks once when `__try_call_val` catches
it, with or without this fix. That is a separate issue.
