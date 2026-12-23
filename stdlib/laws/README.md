# Public operation laws

The [checker](../../scripts/operation_laws.py) checks a wrapper's behavior at
its call boundary. Each declaration specifies the requests the wrapper makes,
their arguments and order, and the result for symbolic inputs and replies.
These statements complement March lemmas. They do not enter the trusted
lemma manifest or give a March caller facts from a new axiom.

For example, the copy contract in [authority.laws](authority.laws) is

```text
File.copy(src,dest) => allow IO.FileRead:src IO.FileWrite:dest file_copy(src,dest)
```

For any source and destination, the first request checks read permission on
the source. A denial returns the original error immediately. Success leads
to a write check on the destination, with the same denial rule. Two grants
lead to one copy request, in source/destination order. Its reply is wrapped
in `Ok`, including when the reply itself is an error. No file contents or
filesystem success are assumed.

The [case laws](cases.laws) include

```text
Option.map(opt,f) => case opt [Some(x) -> $0=f(x); Some($0) | None -> None]
```

The callback is arbitrary. The present branch calls it once with the
payload. The empty branch makes no request. If the callback fails to
return, no continuation runs.

## How to read a law

- The left side binds parameters in order. A bare value on the right
  means return it without requests. A record update preserves fields
  outside the update. Constructor payloads and tuple positions are ordered.
- `$0=@op(arg); $0` requests a named dependency once and returns its
  reply unchanged. `via op` abbreviates this case with all arguments
  in declaration order. `@op` denotes a dependency in the defining
  module's scope. Calls through a parameter or an earlier reply have no
  `@` prefix.
- Each request receives a fresh symbolic reply. A request can also fail
  or diverge, in which case later steps are unreachable. Calls to
  dependencies are opaque, including recursive calls. The law for
  `List.map` is a one-step equation, for example. It does not establish
  termination or a total callback count for an entire list.
- Cases follow the written pattern order. A nested plan in brackets has
  local reply names. A closure `fn(x)[...]` describes its behavior *when
  applied*. Passing a closure to a dependency says nothing about whether
  the dependency invokes it.
- `allow` lists checks in order. The final call returns `Ok(reply)`, or
  `Ok(())` when marked with `!`.
- The SIMD and NativeArray routing tables live in `vector_laws`. They fix
  the operation, width, lane/argument positions and seed order. They make
  no claim about the backend's arithmetic, rounding, ownership or bounds
  behavior. Those require separate backend proofs.

## Checking and maintenance

```sh
dune build bin/main.exe stdlib/lemmas.verified
python3 scripts/stdlib-law-coverage.py --check-operations
python3 scripts/stdlib-law-coverage.py --lemmas-only
python3 scripts/stdlib-law-coverage.py --check-operations --json
python3 scripts/test-operation-laws.py
```

The compiler emits the checked definitions with `--law-coverage-core`. The
checker evaluates the supported core into a symbolic request tree. It
substitutes local bindings, retains calls even when their replies are
discarded, expands early error returns, splits short-circuit conditions,
and checks all written branches. It compares the canonical rendering
against the declared protocol. The rule is conservative. Equivalent
rewrites such as changing a pattern binder may require review. Unsupported
terms, missing public definitions and duplicate claims fail the run.

The authority and vector families were specified using parameter roles and
operation tables. Many of the other equations were mined from existing
implementations and fixed as regression specifications. A passing equation
establishes conformance to that statement, including its choice of defaults.
It cannot establish that the original defaults were desirable. Review the
statement against the API before changing it. There is no automatic update
on a mismatch. The mutation suite checks that compiler-accepted edits to
effects, replies, arguments and callbacks actually break their contracts.

Use `--check-operations --json` to see the statement in `operation_law` alongside
the March lemma inventory. Operation checks are always excluded from the
coverage percentage. An operation law does not discharge an existing
`@[assume]`.
