# Compiled: an interface default method that does work before yielding its lambda crashed (2026-12-16)

First half of `specs/todos/2026-11-23-interface-eager-default-sigbus.md` (the second half, the
actor name clash, stays open as `specs/todos/2026-11-23-app-actor-named-like-library-actor.md`).

```march
interface Peek(a) do
  fn peek_eager : a -> String do
    match Authority.check("IO.FileRead", "/etc/hosts") do
    Ok(_) -> fn _x -> "eager:allowed"
    Err(_) -> fn _x -> "eager:refused"
    end
  end
end
```

`peek_eager(k)` compiled crashed (SIGSEGV, SIGBUS, or "march: out of memory"); the
interpreter printed the right string.

**Cause.** `inject_defaults` (`lib/desugar/desugar.ml`) gives an impl that omits the method
a synthesized one. A default that IS a lambda has its parameters flattened into the method's
own. Any other default kept a zero-parameter clause whose body is the expression, so the TIR
was `fn Peek$K.peek_eager() : (K) -> String`, while every call passes the receiver and reads
the result as a `String`: the argument was dropped and the closure pointer used as the
string. The interpreter evaluated the body once and applied the closure, so it was right.

**Fix.** For a default of arrow type whose body is not a lambda, the synthesized method takes
the method's parameters (`$dflt0`, ...) and applies the body's value to them. The arity is
that of the lambda the body ends in (through `match`, `if`, a block, an annotation), else the
number of arrows in the method's type. The body now runs on each call in every backend (the
interpreter used to run it once, when the impl was registered). Under a dependency grant the
result is the same: the method's frame is the interface's package's.

**Tests.** `test/test_dep_grants.ml`, "an interface default body runs under the grant at
load", now builds and runs the fixture natively as well, with and without a grant.
`specs/lang/core-march-types.md` (default methods) describes the new shape.
