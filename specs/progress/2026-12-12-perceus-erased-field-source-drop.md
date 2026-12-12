# DONE 2026-12-12: an erased value only read through fields was never released

Found by triaging the two `SessionNode.candidates` lambda findings
(`2026-10-12-distributed-stdlib-leaks-from-verifier-sweep.md`).

```march
let fresh = List.filter(linked, fn c -> match c do (g, _, _) ->
  ... g.node_id ... end)
```

The lambda survives defunctionalisation with its tuple element types erased (`c : ('_, '_, '_)`).
The arm takes the tuple's fields over: it releases the two it does not use, then reads
`g.node_id`, and `g` is never released. One `GlobalPid` record leaked per candidate per offer.
With the types known (a user program that does the same with a concrete record), Perceus emits
`dec_rc g` after the read, through the aggregate scope-end drop in `insert_rc_expr`'s `ELet`
case. That drop is gated on `is_aggregate_ty`, which is false for a `TVar`.

## Fix

`Perceus_core.insert_rc_expr`, `ELet` case: the scope-end drop also applies to a `TVar`-typed
binding when every use in its scope is a field read (`used_only_as_field_source`). A value
read through a field is a record at run time. A dec of an erased value is generic
(`march_decrc` checks the pointer). Every other guard of that drop is unchanged: not a
borrowed field, not moved, not a closure free variable, and not the scope's result.

## Tests

No user-level reproduction: user code with a concrete record gets the typed drop, and I found
no way to make a lambda keep erased tuple types outside the stdlib. Checked instead with
`MARCH_VERIFY_TIR_LEAKS=1 --verify-tir` on `test/native/session_party_released.march`: two
findings before, none after. That fixture and `test/session/in_process`, `topology_place` and
`cert_downgrade_after_restart` keep their expected output and run clean under
`MARCH_SANITIZE=1`.
