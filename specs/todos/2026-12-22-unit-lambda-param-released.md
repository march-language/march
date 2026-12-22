# Compiled: `fn _ -> ...` called with no argument releases a garbage register

`[P1]` Found under AddressSanitizer while testing handler unwinding. It does not need
`MARCH_UNWIND`.

```march
let _ = Task.async(fn _ -> do
  sleep_ms(5)
  kill(p)
end)
```

compiled with `MARCH_SANITIZE=1` aborts: `attempting free on address which was not malloc()-ed`,
in the lambda's apply function.

Cause: `Task.async` takes `() -> a` and calls the thunk with no argument (`call_ptr f()`). The
lambda declares one, `_ : ()`. `Perceus.insert_dead_apply_param_drops` releases every parameter
the body never mentions, and it takes unit, `TTuple []`, for an aggregate. So the apply function
starts with `dec_rc _` on whatever its second argument register holds. Without ASan that is
usually an even small number or a stack address, and the damage goes unseen.

Suggested fix: skip `TTuple []` and `TUnit` there and in `insert_owned_aggregate_param_drops`. A
unit value has no cell (`Perceus_core.discarded_call_result_ty` already says so). Expect the IR of
programs with such a lambda to change.
