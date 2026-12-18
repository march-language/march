# Typed `Actor.call`: reply channels with a type, call messages with a payload

Status: design, decisions 1-5 made (2026-12-15, recorded under "Decisions"). Nothing is built.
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
- The caller writes the handler's constructor **without** the reply channel: `Add(5)`, and
  `Get` or `Get()` for a call with no payload (both are accepted, as for every other
  zero-argument message; the docs write `Get()`).
- `Actor.call` returns `Result(T, String)`, `T` taken from the handler.
- Routing is by the handler's own constructor. No sentinel type, no "declared first" rule.
- **The reply channel is linear:** every path through the handler must reply, store the
  channel, hand it to another actor, or abandon it explicitly. Forgetting to reply is a
  compile error, not a timeout.

## Design

### Two builtin types

- **`Reply(a)`**: the reply channel a call handler receives. Opaque and `always_linear`
  (see "The reply channel is linear").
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
actor_call    : (Pid(s), Request(m, a), Int) -> Result(a, String)
actor_reply   : (Reply(a), a) -> Unit          -- consumes the channel
actor_abandon : (Reply(a), String) -> Unit     -- consumes it; the caller gets Err(reason)
```

with `Actor.reply`, `Actor.abandon` and `Actor.ack(r : Reply(Unit))` (= `reply(r, ())`) in
`stdlib/actor.march`. `actor_reply_retain` is removed from the surface: storing the
channel is a move, and the lowering takes the extra runtime reference when a channel is
moved into state.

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

### The reply channel is linear

`Reply(a)` is an `always_linear` type, so the existing linearity checker applies with no
new machinery: a handler's parameters are already tracked (`bind_lam_param` in the
`DActor` arm of `lib/typecheck/typecheck.ml`), and actor state already owns linear fields
for the turn (`specs/lang/linear-types.md`, "Linear Types and Actors").

A call handler must consume `reply_to` exactly once on every path, by one of:

| Use | Meaning |
|---|---|
| `Actor.reply(reply_to, v)` / `Actor.ack(reply_to)` | answer now |
| `{ state with waiter: Some(reply_to) }` | keep it in a state field; answer on a later turn (the old `state.waiter` must be consumed first, `specs/lang/linear-types.md`) |
| `send(other, Work(n, reply_to))` | hand the obligation to another actor (a send moves a linear value); the receiving handler takes it as a non-first parameter, `on Work(n : Int, r : Reply(Int))`, because a first `Reply(T)` parameter makes a handler a call handler |
| `Actor.abandon(reply_to, "busy")` | decline with a reason; the caller's `Actor.call` returns `Err("abandoned: busy")` at once |

So these are compile errors, with the linearity checker's existing messages:

```march
on Get(reply_to : Reply(Int)) do
  if state.ready do
    Actor.reply(reply_to, state.count)
    state
  else
    state                      -- error: the linear value `reply_to` was never used
  end
end

on Get(reply_to : Reply(Int)) do
  Actor.reply(reply_to, 1)
  Actor.reply(reply_to, 2)     -- error: `reply_to` is used more than once here
  state
end
```

**Holding channels across turns.** One pending caller is a state field of type
`Option(Reply(T))`. Many pending callers go in a `LinearMap(Int, Reply(T))` keyed by an
arrival counter (`stdlib/linear_map.march`), since an ordinary `Map`, `List` or `Deque`
may drop or copy what it holds and so cannot hold a linear value. `LinearMap` has no
pop-oldest and iterates in hash order, so a FIFO of waiters keeps `head` and `tail`
counters next to the map: push at `tail`, `LinearMap.take` at `head`.

**Where a channel may go.** A `Reply` may only travel as a direct field of a message sent
with `send` or `Actor.cast`, because the runtime updates a channel's holder only on those
paths. It may be a handler parameter, a `let` or match binding, a state field (or an
`Option` in one), a `LinearMap` value, or a direct argument of an actor message
constructor that is not a call constructor. The checker rejects it anywhere else (slug
`reply_misplaced`): inside a tuple, record, variant or nominal type, in a `send_after`
message, as a spawn argument, in a call payload, or as a reply value.

**The request is linear too.** `Request(m, a)` is always-linear: the runtime stores the
channel into the message itself and cannot copy a shared message (it does not know which
fields are pointers), so a request value is used exactly once.

This changes the two stdlib actors that hold channels today. Both keep them as closures
(`fn ok -> Actor.reply(r, ok)`) in a `Deque` / `List`
(`stdlib/node_queue.march` `Wait`, `stdlib/session_node.march` around line 772). A closure
cannot capture a linear value, so both move to a `LinearMap`. `session_node` also
deliberately drops an older waiter when a newer one arrives; that becomes an explicit
`Actor.abandon(old, "superseded")`, and its caller learns immediately instead of timing
out. These two are the first migration tests. No dedicated linear queue is added:
`LinearMap` with an arrival counter covers the pattern.

**A channel that is dropped anyway.** The checker cannot cover a handler that panics while
holding a channel, an actor that dies with channels in its state or mailbox, or untyped
code. For those the runtime closes the gap with a **table of open calls**: for every call
in flight it records `corr → (caller pid, holder pid, tracked)`. A reply, an abandon or
the caller's timeout closes the entry; anything that loses the channel fails it, which
sends the caller an error envelope so its `Actor.call` returns an `Err` promptly instead
of waiting out its timeout. A free hook on the reply-ref alone is not enough: a message
freed from a dead actor's mailbox is freed without its fields, and a supervised actor
that panics does not release its state or the message it was running. So three paths
fail an entry:

- the **death sweep**: when an actor is reaped, every tracked entry it holds fails;
- the **message-dispose path**: a call message dropped by a mailbox limit, evicted, or
  drained from a dead actor's mailbox fails the call it carries;
- the **free hook**: a reply-ref (its own negative tag, so the resource-free path sees
  it) freed while its entry is still open fails it.

A forwarded channel updates the entry's holder when it is sent. A ref kept with the
untyped `actor_reply_retain` is untracked: the sweep skips it, since it may now live
anywhere. `Actor.abandon` fails the entry on purpose, with the handler's reason.

**What the caller sees.** The causes are told apart, since they call for different
handling (retry, give up, restart the target):

| `Actor.call` returns | When |
|---|---|
| `Err("abandoned: <reason>")` | the holder called `Actor.abandon(reply_to, reason)` |
| `Err("actor died")` | the actor holding the channel (in a running handler, its state or its mailbox) died before replying |
| `Err("abandoned")` | the channel was dropped by a live actor without a reply (untyped code only; typed code cannot do this). Compiled code only: the interpreter has no free event, so there an untyped drop is a timeout, as today |
| `Err("actor not alive")` | the target was already dead when the call was made (today's behaviour, unchanged) |
| the timeout error | no reply and no drop within the timeout (unchanged) |

"Died" is about the actor **holding** the channel, which after a forward is not the
original target. The death sweep reports "actor died". Because an actor's `drop` runs
before it is reaped, the teardown path also marks itself (a per-thread "tearing down
actor P" value set around the release of its state); a reply-ref freed under that mark
by its holder reports "actor died", any other unanswered free reports "abandoned". The
interpreter keeps the same table and fails entries from its actor-death path.

To confirm when building: that an actor's death (crash, kill, normal exit) releases its
state and queued messages, so the hook fires at all; that a panicking handler releases
the message it was running; and that the tag check costs nothing measurable on the
general free path.

### Representation and routing

A call message is the handler's real message: same tag, **field 0 reserved for the reply
channel**, payload in fields 1..n.

- **Construction.** `Add(5)` lowers to an allocation of the `Add` message with field 0
  empty and field 1 = 5. A call constructor is always heap-allocated, including a
  zero-payload one like `Get` (it needs the slot).
- **Compiled `march_actor_call`.** Instead of reading the tag and building a new one-field
  message, it mints the reply-ref as today and stores it into field 0 of the message it
  was given, then sends that message. The message is uniquely owned: `Request` is
  always-linear (see "The request is linear too"). The handler's tag is already the global constructor tag, so the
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

Migration, in three steps:

1. **This change.** `Actor.call` becomes the typed form. Today's behaviour moves to
   `Actor.call_untyped(pid, sentinel, timeout)` and `Actor.reply_untyped(reply_to, v)`,
   same runtime path. Two renames are needed, not one: once `actor_reply` has the type
   `(Reply(a), a) -> Unit`, an un-annotated `reply_to` passed to it infers `Reply(_)` and
   becomes linear, so an untyped handler that replies on only some paths, or captures the
   channel in a closure, would stop compiling. One `forge fix` run does both, across
   files, with no hand edits:
   - a call site that passes a non-`Request` message to `Actor.call` gets the
     `call_not_a_request` error, whose machine fix renames it to `Actor.call_untyped`;
   - an un-annotated handler parameter passed to `Actor.reply` gets a
     `reply_untyped_rename` diagnostic whose machine fix renames that handler's replies to
     `Actor.reply_untyped`. It is an error where the handler no longer compiles (it
     replaces the linearity error) and a hint where it still does.

   The stdlib and examples move to the typed form; `test/native` keeps a few untyped
   fixtures to pin `call_untyped`.
2. **Next release.** An un-annotated parameter passed to `Actor.reply_untyped` warns:
   "`reply_to` is used as a reply channel; annotate it `Reply(T)`". The checker can print
   the `T` it inferred from the reply value, so the warning carries a machine fix too, and
   `forge fix` again migrates with no hand edits. `Actor.call_untyped` and
   `Actor.reply_untyped` warn as deprecated.
3. **The release after.** The warning becomes an error; `Actor.call_untyped`, the
   positional routing and `call_tags` are removed.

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
- The interpreter's timeout behaviour (it cannot preempt a running handler; documented).

## Build order

Each step lands green on its own. The plan reorders this (runtime backstop first, since it
helps today's untyped calls, then the renames, then the typed surface); its four PRs are
the order actually followed.

1. **Types and constructor registration.** `Reply` (always-linear), `Request`, `ci_reply`,
   the typed builtins, the two `check_send_target` errors, `call_untyped`. Typechecker
   tests and `test/errors/` cases, including the linearity rejections above. A typed call
   checks but would misroute, so the typed form is rejected outside tests until step 2.
2. **Runtime and interpreter.** Field-0 reply slot in lowering, `march_actor_call`, the
   interpreter's `actor_call`, the dropped-channel hook (with the teardown flag that
   tells "actor died" from "abandoned") and `Actor.abandon`.
   `test/native` fixtures, interpreted and compiled: payload delivered, call handler not
   first, zero-payload call in both spellings, shared message, channel held across turns,
   forwarded to another actor, abandoned with a reason, handler panics while holding,
   actor killed with a channel in its state and with one in its mailbox, forwarded-to
   actor dies, timeout. Each asserts the exact `Err` string, on both backends.
3. **Migrate** `node_queue` and `session_node` to `LinearMap` first (they are the hard
   cases), then the rest of the stdlib, the examples and the docs; add the machine fix.
4. Sanitizer pass over the new fixtures (the message is reused instead of rebuilt, and
   reply-refs gain a free-path hook: both are reference-counting changes), and the actor
   benchmarks in `bench/` for a regression check.

## Decisions

Made 2026-12-15.

1. **Name.** The typed form takes `Actor.call`; the old form becomes `Actor.call_untyped`.
2. **Un-annotated reply parameters** eventually become an error asking for `Reply(T)`
   (warning first; see Compatibility).
3. **Zero-payload calls** accept both `Get` and `Get()`.
4. **`Actor.ack(reply_to)`** is added for `Reply(Unit)`.
5. **`Reply` is linear** from the start.
6. **A dead holder is distinguishable.** `Err("actor died")` when the actor holding the
   channel dies, `Err("abandoned: <reason>")` for `Actor.abandon`, `Err("abandoned")` for
   an untyped drop.
7. **Many waiters use `LinearMap`.** No dedicated linear queue.
8. **`Actor.abandon(reply_to, reason)`** keeps its name and takes a reason the caller
   sees.
9. **Planning and review (2026-12-17)** changed the backstop (an open-call table, not a
   free hook alone), the migration (`reply_untyped` as well as `call_untyped`, both
   applied by `forge fix`), made `Request` linear, and limited where a channel may go.
   See `specs/plans/2026-12-17-typed-actor-call-plan.md`, "Deviations from the spec".

## Open questions

None. The three "to confirm when building" items under "A channel that is dropped anyway"
are implementation checks, not design choices.
