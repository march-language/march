# A call constructor across the module export bridge

Typed `Actor.call` (specs/progress/2026-12-18-typed-actor-call-typecheck.md) marks a call
handler's constructor with `ctor_info.ci_reply`. The export bridge
(`ExCtor` in `lib/typecheck/typecheck.ml`) carries a constructor's name and arity only and
sets `ci_reply = None`, so a module that sees an actor only through that bridge would treat
its call constructors as plain messages: `Actor.call(pid, Other.Get, t)` reports
`call_not_a_request`.

Not observed: a typed call to an actor in another module of the same program works in
both backends when the modules are loaded together (`MARCH_LIB_PATH`). Find which builds
reach constructors through the bridge (a separately checked forge dependency, the LSP's
per-file check) and write a fixture for one.

Done when: such a fixture calls a typed handler of an actor in another module, and it
compiles and runs in both backends.
