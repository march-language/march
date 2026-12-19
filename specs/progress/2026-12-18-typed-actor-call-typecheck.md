# Typed `Actor.call`: the typechecker (plan Tasks 6 and 7)

Design: `specs/2026-12-15-typed-actor-call-design.md`. Plan: `specs/plans/2026-12-17-typed-actor-call-plan.md`.

## Types

- `Actor.Reply(a)` and `Actor.Request(m, a)` are builtin types (`builtin_types`), both
  always-linear under their qualified names only, so `Http.Request` is unaffected.
- A bare `Reply(T)` annotation means `Actor.Reply(T)` unless a type named `Reply` is in
  scope (`surface_ty`; `reply_annotation` for handler parameters).
- They print as `Reply(Int)` and `Request(Counter, Int)`: a request shows its actor's
  name, not the generated `Counter_Msg`.

## Call constructors

- `ctor_info.ci_reply = Some t` when a handler's first parameter is annotated
  `Reply(t)`. `register_actor_ctors` drops that parameter from `ci_arg_tys`, so
  `Bump(5)` has the payload's arity. The two module pre-pass copies of its body now
  call it.
- `instantiate_ctor` gives such a constructor the type
  `Request(<Actor>_Msg, t)`.
- Across the module export bridge, a constructor keeps only its name and arity, so
  `ci_reply` is `None` there. Calling a typed handler of an actor declared in
  another module is a follow-up.

## Builtins and stdlib

- `actor_call : (p, Request(m, a), Int) -> Result(a, String)`
- `actor_reply : (Reply(a), a) -> Unit`
- `actor_abandon : (Reply(a), String) -> Unit`
- `Actor.call`, `Actor.reply`, `Actor.abandon` and the new `Actor.ack` carry these
  types as annotations. Without them a module that reaches `Actor` through the
  registry sees fully generic wrappers.

## Diagnostics

- `reply_untyped_rename`, in `check_untyped_reply_param`: an unannotated first
  parameter that typed `Actor.reply` turned into a `Reply`.
  - It is an error when it replaces the linearity errors raised on that parameter
    while the handler was checked, and a hint otherwise.
  - Its machine fix renames each `Actor.reply` / `actor_reply` on the parameter.
  - `Calls.calls_with_args`, the shared call walker now with arguments, finds those
    calls.
- `call_not_a_request` and `call_sent_as_cast` run after an application is inferred,
  from the argument types in `type_map`.
  - `call_not_a_request` replaces the type mismatch against `Request`.
  - Its untyped case carries a fix that renames the callee to `Actor.call_untyped`.
  - A request's actor is checked against the pid by `check_send_target`.
- `reply_misplaced` has two halves:
  - Declarations, in `check_reply_placement_decl`: a type's fields, state fields
    other than `Reply`, `Option(Reply)` or a `LinearMap` value, call payloads,
    `Reply(Reply(_))`.
  - Expressions: a tuple, a constructor other than `Some` or a non-call message, a
    call's payload, a reply's value.

## Tests

Rejected programs are in `test/errors`, with goldens: `call_not_a_request_{1,2}`,
`call_sent_as_cast_{1,2}`, `reply_misplaced_{1..6}`, `reply_untyped_rename_{1..4}`,
`type_mismatch_{61,62,63}`, `constructor_arity_1`, `linear_*` (one each). They are
not in `specs/lang/types/reject`: a case there is also a march-lean obligation (the
two-repo rule). The accepted programs are runnable fixtures added with the backends.
