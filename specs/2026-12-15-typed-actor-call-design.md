# Typed `Actor.call`: reply channels with a type, call messages with a payload

Status: design, waiting for review. Nothing is built.
Todos: `specs/todos/2026-12-13-actor-call-message-payload.md` (payload),
`specs/todos/2026-11-04-actor-call-reply-untyped.md` (reply typing, reply-covariance law).

## The problem

`Actor.call` is the synchronous request-reply primitive. Today it has three gaps, and they
share one cause.

**1. A call cannot carry arguments.** `Actor.call(pid, msg, timeout)` reads only the
constructor tag of `msg`, frees it, and sends the target a fresh message whose single field
is the reply channel (`march_actor_call`, `runtime/march_runtime.c`). So this is accepted
and the `5` never arrives:

```march
Actor.call(pid, Add(5), 1000)
```

**2. Nothing types the reply.** `actor_call : (Pid(a), b, Int) -> Result(c, String)` and
`actor_reply : (a, b) -> Unit` (`lib/typecheck/typecheck_builtins.ml`) are unconnected. A
handler that replies with an `Int` and a caller that uses the result as a `String` both
check. `Actor.reply(state.count, reply_to)`, arguments swapped, checks too.

**3. Routing is positional.** The documented pattern needs a separate sentinel type
(`type GetReq = GetReq`), whose constructor index (0) selects the actor's first handler.
The call handler must be declared first, the sentinel must not share the handler's name,
and the interpreter and the compiled runtime agree only on that exact pattern (the
interpreter tries a same-named handler first, `lib/eval/eval_builtins.ml`).

The common cause: a call handler is not distinguishable from any other handler. In
`on GetCount(reply_to)`, `reply_to` is an ordinary untyped parameter, so the typechecker
cannot know that callers should omit it, what type comes back, or which handler a call
means.

## What it will look like

```march
actor Counter do
  state { count : Int }
  init  { count: 0 }

  on Inc(n : Int) do
    { state with count: state.count + n }
  end

  on Get(reply_to : Reply(Int)) do
    Actor.reply(reply_to, state.count)
    state
  end

  on Add(reply_to : Reply(Int), n : Int) do
    let total = state.count + n
    Actor.reply(reply_to, total)
    { state with count: total }
  end
end

fn main() do
  let pid = spawn(Counter)
  match Actor.call(pid, Add(5), 1000) do      -- Result(Int, String)
    Ok(n)  -> println("total = " ++ int_to_string(n))
    Err(e) -> println("error: " ++ e)
  end
  let _ = Actor.call(pid, Get, 1000)          -- no sentinel type, any handler position
end
```

- A handler whose **first parameter is annotated `Reply(T)`** is a call handler.
- The caller writes the handler's constructor **without** the reply channel: `Add(5)`, `Get`.
- `Actor.call` returns `Result(T, String)`, `T` taken from the handler.
- Routing is by the handler's own constructor. No sentinel type, no "declared first" rule.

## Design

### Two builtin types

- **`Reply(a)`**: the reply channel a call handler receives. Opaque; the only operations
  are `Actor.reply` and `Actor.reply_retain` (today's `actor_reply_retain`, used by
  `stdlib/node_queue.march` and `stdlib/session_node.march` to answer on a later turn).
- **`Request(m, a)`**: a call message for an actor whose message type is `m`, expecting a
  reply of type `a`. Users never write it; it is what `Add(5)` has as its type.

### Typing

The whole feature is ordinary Hindley-Milner once the constructor is registered correctly.
No special inference rule for `Actor.call`.

`register_actor_ctors` (`lib/typecheck/typecheck.ml`) registers one constructor per
handler in the actor's `<Actor>_Msg` type. For a handler whose first parameter's
annotation is `Reply(T)`:

- the constructor's argument types are the **remaining** parameters;
- its result type is `Request(<Actor>_Msg, T)` instead of `<Actor>_Msg`. `ctor_info`
  gains `ci_reply : Ast.ty option` to carry `T`.

The builtins become:

```
actor_call         : (Pid(s), Request(m, a), Int) -> Result(a, String)
actor_reply        : (Reply(a), a) -> Unit
actor_reply_retain : Reply(a) -> Reply(a)
```

What falls out, with no further rules:

| Program | Result |
|---|---|
| `Actor.call(pid, Add(5), t)` used as `Ok(s) -> "x" ++ s` | type error: `Int` vs `String` |
| `Actor.reply(state.count, reply_to)` | type error: `Int` is not a `Reply(_)` |
| `Actor.reply(reply_to, "five")` in a `Reply(Int)` handler | type error |
| `Actor.call(pid, Add("x"), t)` | type error at the constructor argument |
| `Actor.call(pid, Add, t)` (missing payload) | constructor arity error |
| `send(pid, Add(5))` / `Actor.cast(pid, Add(5))` | error: `Add` is a call; see below |
| `Actor.call(pid, Inc(1), t)` | error: `Inc` is not a call handler |

The last two need one check each, in `check_send_target` (which already inspects the
message constructor): a `Request(_, _)` passed to `send`/`cast` reports "`Add` is a call
handler of `Counter`; use `Actor.call`", and a plain `<Actor>_Msg` passed to `Actor.call`
reports "`Inc` does not take a reply channel; use `Actor.cast`, or give it a
`Reply(T)` first parameter".

**Which actor?** A pid is typed `Pid(state)`, by the actor's state type, not its identity,
so the reply type cannot come from the pid. It comes from the message constructor, which
belongs to exactly one actor's message type. The existing send-target check (does this
constructor's actor fit this pid's state type?) applies to calls unchanged.

**Inside the handler** the parameter list is checked as written: `reply_to : Reply(Int)`,
then the payload. Only the caller-facing constructor drops the first parameter.

### What `Reply` is not (in this design)

`Reply(a)` is **not linear** in this design. "Reply exactly once" is the right law and
March has linear types (actor state may already own linear fields), so a linear `Reply`
is plausible. It is left out here because it is a second, separable decision: it changes
what every call handler must do on every path (including error paths), it interacts with
`Actor.reply_retain` (which today takes a second runtime reference so a channel can be
stored and answered on a later turn), and it can be added later without changing the
syntax above. Until then the behaviour is today's: a handler that never replies makes the
caller time out, and a reply to a call that has already returned is not delivered as the
answer to a later call (replies carry a per-call correlation id,
`march_actor_call_unwrap`). See open question 5.

### Representation and routing

A call message is the handler's real message: same tag, **field 0 reserved for the reply
channel**, payload in fields 1..n.

- **Construction.** `Add(5)` lowers to an allocation of the `Add` message with field 0
  empty and field 1 = 5. A call constructor is always heap-allocated, including a
  zero-payload one like `Get` (it needs the slot).
- **Compiled `march_actor_call`.** Instead of reading the tag and building a new one-field
  message, it mints the reply-ref as today and stores it into field 0 of the message it
  was given (which it owns; if the message is shared, it copies first), then sends that
  message. The handler's tag is already the global constructor tag, so the
  index-to-tag translation (`call_tags`) is skipped, exactly as the runtime already does
  when handed the actor's own constructor.
- **Interpreter `actor_call`.** `VCon("Add", args)` becomes `VCon("Add", ref :: args)` and
  is routed by name, which is already its first routing rule.
- **Dispatch.** The actor's dispatch switch and the handler's parameter binding do not
  change: the handler has always received the reply channel as its first field.

This also makes the two backends agree by construction: both route by the handler's own
constructor.

### Compatibility

Existing code uses two untyped forms, in roughly 50 files in this repository (stdlib,
examples, `test/native`) and in downstream projects:

```march
on GetCount(reply_to) do ... end          -- un-annotated first parameter
Actor.call(pid, GetReq, 5000)             -- separate sentinel type, positional
actor_call(pool, Checkout(0), 5000)       -- own constructor with a placeholder argument
```

Proposed migration, in two steps:

1. **This change.** The typed form above is added. The untyped form keeps working through
   `Actor.call_untyped(pid, sentinel, timeout)`, which is today's `Actor.call` under a new
   name, with today's runtime path. A call site that passes a non-`Request` message to
   `Actor.call` gets an error that names `Actor.call_untyped` and carries a machine fix, so
   `forge fix` migrates a project mechanically. The stdlib and examples are migrated to the
   typed form in the same PR; `test/native` keeps a few untyped fixtures to pin
   `call_untyped`.
2. **A later release.** `Actor.call_untyped` warns as deprecated, then is removed along
   with `call_tags` and the positional routing.

The alternative, keeping `Actor.call` untyped and naming the new one something else
(`Actor.ask`), breaks nothing but leaves the good name on the unsafe form permanently.
See open question 1.

### Docs and diagnostics

- `specs/lang/actors.md` "Synchronous Request-Reply": rewritten around the typed form; the
  sentinel pattern moves to a short "older code" note.
- `stdlib/actor.march` header and the `call`/`reply` doc strings.
- New error slugs with `--explain` pages and `test/errors/` cases: call message passed to
  `send`/`cast`, plain message passed to `Actor.call`, reply type mismatch (labelled at the
  `Actor.reply` and at the handler's `Reply(T)`).
- Tree-sitter: no grammar change (`Reply(Int)` is an ordinary type application).

## What this unlocks

Both are in `2026-11-04-actor-call-reply-untyped.md` and are **not** part of this change:

- **Reply-covariance across a hot deploy.** With `T` known per call handler, the schema
  writer can record it (`"reply"` / `"reply_refine"` in `.schemas.json`) and
  `--check-migration` can require new-reply-implies-old.
- **Refinements on replies.** `Reply({Int | _ >= 0})` becomes an obligation at each
  `Actor.reply` and a fact at the caller's `Ok(v)`, so actor contracts compose across calls.

## Not in scope

- Calls across nodes. `march_actor_call` resolves its target in the local actor table;
  this design does not change what a call to a remote pid does.
- A typed error (`Result(a, CallError)` instead of `Result(a, String)`).
- Linear reply channels (above).
- The interpreter's timeout behaviour (it cannot preempt a running handler; documented).

## Build order

Each step lands green on its own.

1. **Types and constructor registration.** `Reply`, `Request`, `ci_reply`, the two
   `check_send_target` errors, `call_untyped`. Typechecker tests and `test/errors/` cases.
   At this point a typed call checks but would misroute, so the typed form is rejected
   outside tests until step 2.
2. **Runtime and interpreter.** Field-0 reply slot in lowering, `march_actor_call`, the
   interpreter's `actor_call`. `test/native` fixtures run interpreted and compiled: payload
   delivered, call handler not first, zero-payload call, shared message, reply held across
   turns, timeout.
3. **Migrate** the stdlib, examples and docs; add the machine fix.
4. Sanitizer pass over the new fixtures (the message is now reused instead of rebuilt, a
   reference-counting change), and `bench/` actor benchmarks for a regression check.

## Open questions

1. **Name.** Take `Actor.call` for the typed form and rename the old one
   (`call_untyped`), as proposed, or leave `Actor.call` alone and add the typed form under a
   new name? The proposal breaks untyped call sites at compile time, with a machine fix.
2. **Un-annotated reply parameters.** Should `on Get(reply_to)` with no annotation stay an
   untyped handler forever, or eventually become an error asking for `Reply(T)`?
3. **Zero-payload spelling.** `Actor.call(pid, Get, t)` (bare constructor, proposed) or
   `Get()`?
4. **Replying with nothing.** A call used only as a synchronisation point would be
   `Reply(Unit)` and `Actor.reply(reply_to, ())`. Worth an `Actor.ack(reply_to)` helper?
5. **Linear `Reply`.** Make the reply channel linear now (the handler must reply or store
   it on every path), or ship non-linear and tighten later?
