# A panic message built at run time leaks when `__try_call_val` catches it

Found 2026-12-07 while testing the try-call thunk capture fix.

```march
match __try_call_val(fn _ -> panic("boom " ++ int_to_string(i))) do
Ok(n) -> n
Err(_) -> 1
end
```

leaks one object per call in a compiled binary (`live_allocs()` +1000 over 1000 calls). The same
loop with a literal message, `panic("boom")`, leaks nothing. Likely the String passed to `panic`
is never released after the longjmp: `march_caught_panic_message` builds the Err payload from it,
and nothing drops the original.

Small in practice (a caught panic is an error path), but depot's `Pool.with_conn` and
`Depot.Transaction.run` catch every callback panic this way.
