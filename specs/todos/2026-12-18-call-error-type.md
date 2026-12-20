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

## Proposal (2026-12-20, not implemented: a breaking API change)

### The type

In `stdlib/actor.march`, beside `call`:

```march
type CallError =
    Timeout              -- no answer within timeout_ms
  | Abandoned(String)    -- Actor.abandon(reply_to, reason); "" for the runtime's own
                         -- (a handler returned without replying, a request dropped unread)
  | ActorDied            -- the actor holding the reply channel died
  | NotAlive             -- the target was dead when the call was made
  | NotFound             -- no actor behind the pid (compiled: no green thread)
```

`Actor.call : (Pid(s), Request(m, a), Int) -> Result(a, CallError)`, and the builtin
`actor_call` in `lib/typecheck/typecheck_builtins.ml` likewise. `CallError.to_string` gives
today's strings exactly (`"abandoned: " ++ r`, `"abandoned"` for `Abandoned("")`, `"actor
died"`, ...), so a caller that only prints the error keeps its output. A `Show` impl uses it.

`Actor.call_untyped` keeps `Result(a, String)`: it is deprecated
(`2026-12-18-actor-call-untyped-deprecation.md`) and changing it would migrate code twice.

### Where the values are built

- Compiled: `actor_call_wait` (timeout, today `"no reply (timeout or unhandled Call)"`),
  `actor_call_send` (`"actor not alive"`, `"actor not found"`, and
  `"actor_call: not in scheduler context"`, which becomes a panic: it is a misuse, not an
  outcome), `open_call_fail` / `send_call_err` and `call_msg_lost` (`"actor died"`,
  `"abandoned"`), `march_actor_abandon` (`"abandoned: " ++ reason`), all in
  `runtime/march_runtime.c`. They build an `Err` holding a heap String; they would build
  the ctor cell instead, with the tags fixed by the declaration order above (a test pins
  the order against the C constants, like the other stdlib types the runtime builds).
- Interpreter: `open_calls` / `open_call_fail` in `lib/eval/eval_runtime.ml` and the
  `actor_call_impl` timeout (`"timeout"`) in `lib/eval/eval_builtins.ml`.
- The two backends disagree on the timeout text today (`"timeout"` interpreted, `"no
  reply (timeout or unhandled Call)"` compiled); the variant removes that difference.
- JS has no `actor_call` yet, so nothing to change there.

### Stdlib callers

None matches on the strings. `NodeQueue` (`take_evicted`, `BlockSender`) and
`SessionNode.await_outcome` match `Err(_)` only, so they compile unchanged. Only
`stdlib/actor.march` (`call`'s signature and docs) and the docs that show the strings
change: `specs/lang/actors.md` ("Synchronous Request-Reply", the Builtins Reference row),
the `Actor.call` / `abandon` doc strings, `docs/overload-resilience.md`, the march-lang
SKILL.

### `forge fix` migration

A typechecker diagnostic on a `Result(_, CallError)` scrutinee whose `Err` arm has a
String pattern, with a machine fix per arm:

| Before | After |
|---|---|
| `Err("actor died")` | `Err(ActorDied)` |
| `Err("abandoned")` | `Err(Abandoned(""))` |
| `Err("abandoned: superseded")` (any literal suffix) | `Err(Abandoned("superseded"))` |
| `Err("actor not alive")` | `Err(NotAlive)` |
| `Err("actor not found")` | `Err(NotFound)` |
| `Err("no reply (timeout or unhandled Call)")`, `Err("timeout")` | `Err(Timeout)` |
| `Err(e) -> ... e ...` where `e` is used as a String | `Err(e) -> ... CallError.to_string(e) ...` |
| `Err(e) when e == "actor died"` and similar guards | the constructor pattern, guard dropped |

A string pattern it cannot map (a prefix test with `String.starts_with`, a computed
comparison) gets no fix and keeps the type error. The same rewrite of an `==` comparison
outside a match (`if e == "actor died"`) is offered as `e == ActorDied` (`CallError`
derives `Eq`). In-repo: 16 `.march` files under `test/`, `bench/` and `stdlib/` mention
one of the strings (most in comments); the fixtures that print the error keep their
`.expected` through `to_string`.

### Order

1. Add `CallError` and `to_string`, unused (non-breaking).
2. The `forge fix` rule, with a `test/errors` golden per row above and a
   `forge/test/test_build_check.ml` migration test like `test_fix_migrates_untyped_actor_call`.
3. Flip `actor_call` / `Actor.call` and both backends in one PR, with a CHANGELOG
   "Changed" entry naming the migration. It should ride the same release as the untyped
   API's deprecation, so users migrate their call sites once.

## Blocked: the name `CallError` is taken (2026-12-20)

Implementing the proposal as written hit a design question it does not settle:
stdlib already has a `CallError`, `RemoteCall.CallError` (`stdlib/remote_call.march`,
used bare by `node_call.march` and `node_rpc.march`). Types share one global namespace,
so a second `CallError` in `mod Actor` breaks two ways:

- **Typechecking.** A module-declared type's bare name is its canonical identity
  (`typecheck_builtins.ml`'s `FileError` comment), so `Actor.CallError` and
  `RemoteCall.CallError` unify: `fn f(e : RemoteCall.CallError)` accepts
  `Actor.ActorDied` with no error. The builtin's bare `TCon ("CallError", [])` names
  both.
- **Codegen.** A type whose short name another type shares is "colliding"
  (`lib/tir/collision_set.ml`): it is forced Boxed and its constructors get global tags
  from a counter in the collision range (`0x02000000+`, `variant_ctor_tags` in
  `lib/tir/llvm_toplevel.ml`), which depend on the build's type order. The C runtime
  cannot build a cell with fixed `CALLERR_*` tags for such a type; compiled code then
  matches tag `0x02000035` against the runtime's `1` and crashes (SIGSEGV).

Constructor names collide too, which is milder: `Timeout` (`WebSocket.SelectResult`)
and `NotFound` (`File.FileError`, `Dns.DnsError`). A pattern with a known scrutinee type
resolves by type, but a bare `Err(NotFound)` with no expected type is ambiguous, so the
`forge fix` rows should write qualified constructors (`Actor.NotFound`).

Options (needs the owner's pick):
1. Another name for the actor type, e.g. `Actor.CallFailure` (no existing type or module
   by that name). The constructors can stay as proposed.
2. Rename `RemoteCall.CallError` (a second breaking change, to the node RPC API).

With a non-colliding name (tried with `CallFailure`) the rest works as proposed: the
interpreter and the compiled runtime return the same values for `Abandoned(r)`,
`Timeout`, `NotAlive`, `to_string`, `${e}` and `==`. That attempt is on branch
`claude/actor-call-error` (WIP commit): the runtime's error envelope carries a
`CALLERR_*` code plus the abandon reason, `call_err_result` builds the cell for a typed
call or the legacy text for `call_untyped` and inspect, `actor_call_req` without a
scheduler panics, the interpreter's `call_failures` holds a `call_error` variant, and the
HCR ABI goes to v8 (a v8 patch reads Err as a cell, so a v7 process must refuse it).

One more thing seen there: in `stdlib/actor.march`, an `impl Show(CallFailure)` whose
`show` called the nested `CallFailure.to_string(e)` looped forever compiled (the
interpreter was fine), and the same shape in a user module did not. Inlining the match
in `show` avoided it; worth a look when this lands.
