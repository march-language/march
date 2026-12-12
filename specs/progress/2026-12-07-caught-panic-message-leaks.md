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

## Fixed 2026-12-12

Cause: on the catcher path `march_panic` did `k->msg = march_string_lit(ms->data, ms->len)`,
a copy, and never released `ms`, which the panic owned: `panic_` / `todo_` are in
`extern_owned_builtins`, the `panic` builtin (`march_panic_user`) is unlisted and so owned by
default, and every runtime panic passes a fresh `march_string_lit`. A literal message did
not leak only because it is immortal. The same reference leaked on the actor-crash path
(`crash_jmp`) and in the test runner path, and `try_finally`'s re-raise leaked the fresh
message it builds as well (two per catch through `try_finally`).

Fix (runtime/march_runtime.c): a thread-local `march_panic_msg_owned`, set by
`march_panic_ext`, `march_todo_ext`, `march_panic_user`, `march_unreachable_ext` and a new
`march_panic_owned` (now used by every runtime `march_panic(march_string_lit(...))`, the
test-assertion report, the `try_finally` re-raise and `vault_panic` in march_extras.c), and
consumed by `march_panic`. When set, the catcher takes `ms` itself instead of a copy (and
`march_caught_panic_message` releases it), and the crash and test paths release it after
copying. Any other caller of `march_panic` keeps the old copy-and-leave behaviour.

`test/native/caught_panic_message_leak_probe.march`: 500 caught panics each for a built
`panic`, a built `todo`, a read Err message, division by zero, a `try_finally` re-raise, and a
shared message the caller still compares afterwards (the over-release witness). Main: 500
left each (1000 for `try_finally`); now 0, and clean under `MARCH_SANITIZE=1`.

This also covers the `unreachable` message the 2026-10-12 LSan sweep listed as abandoned
(`2026-10-12-lsan-sweep-remaining-leaks.md`, "Not bugs (not suppressed)").
