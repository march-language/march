# `Actor.call`'s error as a variant, not a `String`

`[P3]` `Actor.call` returns `Result(a, String)`, and callers tell the reasons apart by
matching strings: `"actor died"`, `"abandoned"`, `"abandoned: " ++ reason`,
`"actor not alive"`, `"actor not found"`, and the timeout's message
(`stdlib/session_node.march` `await_outcome` matches on these). A variant would let the
typechecker check those matches:

```march
type CallError = Timeout | Abandoned(String) | ActorDied | NotAlive | NotFound
```

`Abandoned("")` is the runtime's own abandonment (a handler that returned without
replying, a request dropped by a full mailbox). Changing the result type breaks every
caller that matches on the string, so it needs its own migration: a `forge fix` from each
string pattern to its constructor, and from `Err(e) -> ... e ...` to
`Err(e) -> ... CallError.to_string(e) ...`. The strings are built where a call fails: the
open-call table and `call_msg_lost` in `runtime/march_runtime.c`, and `open_calls` in
`lib/eval/eval_runtime.ml`.
