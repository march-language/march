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

## Proposal (2026-12-20, approved; implemented with the name `CallFailure`, below)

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
| `Err("actor not found")` | `Err(NotFound)` (shipped as `ActorNotFound`) |
| `Err("no reply (timeout or unhandled Call)")`, `Err("timeout")` | `Err(Timeout)` (shipped as `CallTimeout`) |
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

## The name `CallError` was taken (2026-12-20)

Decision 2026-12-20: name it Actor.CallFailure.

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

The checker and codegen half of the collision is filed as
`specs/todos/2026-12-20-same-short-name-types-unified.md`.

## Fixed (2026-12-20)

As proposed, with the name `Actor.CallFailure`:

- `stdlib/actor.march`: `type CallFailure` (derives `Eq`), `Actor.CallFailure.to_string`
  (the old strings exactly), a `Show`, and `Actor.call : ... -> Result(a, CallFailure)`;
  the builtin `actor_call` likewise (`lib/typecheck/typecheck_builtins.ml`). `Show`
  repeats `to_string`'s match: calling the nested function from it loops forever
  compiled (`specs/todos/2026-12-20-compiled-show-nested-to-string-loops.md`).
- Compiled (`runtime/march_runtime.c`): the error envelope carries a `CALLERR_*` code
  (`march_runtime.h`, the declaration order) and the abandon reason; `call_err_result`
  builds the `CallFailure` cell (stamped with its type id) for a typed call, and the old
  text for `call_untyped` and `inspect_state`. A typed call outside the scheduler panics.
- Interpreted (`lib/eval/eval_runtime.ml`): `call_failures` holds a `call_error`
  variant, turned into the value or the text at the call. The untyped late reply's text
  is now the timeout text on both backends (it was "call timed out" interpreted).
- HCR runtime ABI 7 -> 8: a patch built now reads the error as a cell. Inside a v8 process
  every caller, old epoch or new, was built by a v8 compiler, so none sees a String; a
  v7 process refuses the patch by identity and needs one restart.
- JS has no `actor_call`; the JIT links the same runtime.
- Migration: `call_failure_string` (`lib/typecheck/typecheck_unify.ml`,
  `migrate_call_failure_*` in `typecheck.ml`) replaces the type mismatch with fixes that
  write qualified constructors (`Actor.CallTimeout`, `Actor.ActorNotFound`) or `Actor.CallFailure.to_string(e)`. A helper whose parameter is
  unannotated infers `String` from its own body first, so it gets a plain type error at
  the call instead (`actor_handler_tail_field_projection` was migrated by hand). Goldens
  `test/errors/call_failure_string_{1..12}`, explain page
  `specs/lang/errors/call_failure_string.md`, and
  `forge/test/test_build_check.ml` `test_fix_migrates_call_failure`.
- Callers: 26 `test/native` fixtures, `bench/`, `examples/gpu_spike`, the docs; the 68
  native/interp fixture outputs that reach a call are unchanged.

## Renamed (2026-12-21)

Decision 2026-12-21: `Timeout` -> `CallTimeout`, `NotFound` -> `ActorNotFound`;
`Abandoned(String)`, `ActorDied` and `NotAlive` keep their names.

As first shipped on the branch, `Timeout` and `NotFound` broke correct programs that
never mention `Actor`. A bare constructor with no expected type resolves to one
candidate, and the new nullary `Actor.NotFound` / `Actor.Timeout` won it:
`Err(NotFound(h))` against a `Dns.DnsError` in an unannotated function, and
`NotFound("x")` as a value, became "expects 0 argument(s)"; bare `Timeout` for a
`WebSocket.SelectResult` became a `CallFailure` / `SelectResult` mismatch
(`test/errors/cap_result_unhandled_5` changed message the same way). Arity could not
have told the two `Timeout`s apart, both being nullary, so the constructors were renamed
instead. No other stdlib type declares the new names.
