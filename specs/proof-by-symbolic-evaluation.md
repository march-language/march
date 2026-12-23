# Parameterized value proofs

A symbolic lemma is an ordinary March theorem with named parameters and a
single unit body. Its Boolean predicate is typechecked and then evaluated
with a different symbolic value for each parameter.

```march
@[lemma]
@[symbolic]
fn preserve_duplicate(x : Int)
  : {Unit | Sort.mergesort_by([x, x], fn a -> fn b -> a <= b) == [x, x]} do () end
```

This proves duplicate preservation for every integer on the two-equal-element
input. It does not establish arbitrary-length permutation preservation.
For an arbitrary-length example, [UnrestrictedLaws](../stdlib/unrestricted_laws.march)
uses a list and a pure callback as independent parameters.

```march
@[lemma]
@[symbolic]
fn mapped_length(xs : List(Int), f : Int -> Int)
  : {Unit | List.length(List.map(xs, f)) == List.length(xs)} do () end
```

The checker proves the empty case and a step with an arbitrary head and tail.
It checks the recursive call on the immediate tail and the callback argument
before using the induction hypothesis. An unrecognized recursion fails closed.
Other supported traversals include counting a list, first-match search and
left folds. Folds retain the input order, callback and initial accumulator.
Callback parameters denote total pure functions. Their values are arbitrary
but repeated applications to the same arguments agree.

## Checking and trust

The [evaluator](../lib/refinecheck/lemma_symbolic.ml) follows resolved calls
into March definitions and evaluates supported callbacks with their captured
bindings. It does not use a callee's assumed result contract to compute its
value. Symbolic Boolean choices require success on both paths, including
repeated uses of the choice. Unknown constructor shapes, unavailable calls,
unsupported effects, invalid reads and exhausted evaluation budgets fail
the proof. This procedure does not substitute samples or run the native program.

Primitive rules belong to the trusted checker. For example, the evaluator
models ring buffers as bounded sequences, tracks consumption of each version,
and models uniform SIMD operations lane by lane. Some results remain opaque.
Equal symbolic hashes do not imply equal keys. A uniform sign-mask law says
nothing about numerical accuracy. Floating-point equality must account for NaN.
These proofs rely on the backend implementing the modeled primitive semantics.
They do not verify backend code or extend the SMT reflection fragment for callers.

## Exact preservation and response laws

Use `same_value(x, y)` in a symbolic proof to establish that a value passed
through unchanged. This works for an arbitrary callback or a payload containing
NaN. It checks the original symbolic inputs and lossless constructors. Two
different inputs, two equal lengths and two unevaluated computations provide
no evidence of identical contents. This proof rule cannot establish inequality.

```march
@[lemma]
@[symbolic]
fn map_fallback(m : Map(Int, String), key : Int, fallback : String,
                cmp : Int -> Int -> Bool, reply : Option(String))
  : {Unit | on_result(Map.get_or(m, key, fallback, cmp),
                      Map.get(m, key, cmp), reply,
                      Option.unwrap_or(reply, fallback))} do () end
```

Here `reply` ranges over every outcome of the lookup. The checker enters
`Map.get_or`, checks that it makes exactly one specified lookup with those
arguments, substitutes the arbitrary answer and checks the returned value
on every path. A missing lookup, a duplicate lookup, a different key or a
wrong default fails the proof. Only `get_or` receives coverage. The proof
leaves the implementation of `get`, including its comparator and collision
behavior, as a separate obligation. The same rule checks protocol handlers
against every possible decode result, including malformed messages and
arbitrary-length payloads.

A constructor premise such as `Err(reason)` or `Ok(scopes)` restricts
only the dependency response. Every subject input and every payload of
that constructor is still arbitrary. For instance, the Regex replacement
laws show that an invalid pattern leaves any input text unchanged. They
make no claim about which patterns compile. A fold request may include
a callback with captured inputs, conditionals, resolved calls, constructors
and tuples. The checker compares its structure modulo parameter names.
A request can also call a function unpacked from an input, such as the
folder of an arbitrary sequence. In both cases the proof checks how the
caller uses the callback and leaves the callback implementation open. Swapping key
and value, dropping a pair or capturing a different value fails the proof.

The handle laws use the same rule at the runtime boundary. For example,
`on_result(read_chunk(h, size), handle_enter(h, 1), -1, Err(Closed))`
checks that a refused file handle entry returns the closed error immediately,
before any raw read. The handle and size range over all inputs. The premise
uses the runtime refusal sentinel. It does not assert when entry will fail.
The other supported handle cases are the borrowed socket marker from
`handle_aux` and both outcomes of `handle_close`.

## Ordered calls

```march
@[lemma]
@[symbolic]
fn insert_cleanup(table : Vault(v), key : k, value : v, won : Bool, freed : List(v))
  : {Unit | on_results(Vault.put_new(table, key, value),
              vault_put_new(table, key, value, 0), won,
              vault_reap(table, key), freed, won)} do () end
```

This checks the zero TTL, cleanup of the same key after either outcome,
and preservation of the insertion result for every list of reclaimed values.
It leaves the atomicity of the primitive and the actual contents of the
table to separate proofs.

`on_results` specifies two calls in execution order. Each response parameter
is fresh. The second request may use the first reply. For example,
`HttpClient.step_default_headers` must add Accept to the request returned
by the User-Agent update. Reusing the original request fails the proof.
The checker rejects a missing, extra or reordered boundary call, and rejects
effects it cannot model. Only the subject receives coverage.

When a function returns a step, a subject such as
`(HttpClient.step_bearer_auth(token))(req)` checks both construction and
application to an independent request. A send request checks the destination
and message passed to the enqueue operation. Delivery and processing by a
remote actor are separate obligations.

## Attached capability dispatch

```march
@[lemma]
@[symbolic]
fn session_emit_dispatch(c : Cap(Session.Live), ep : Int, to : Int, msg : Bytes)
  : {Unit | dispatches_attached(Session.emit(c, ep, to, msg), c, "emit", ep, to, msg)} do () end
```

Given an attached dictionary, this checks the entire wrapper body. It
must select the dictionary of the stated capability, call its named method
once with the exact arguments in order and return the result unchanged.
The checker also accepts a helper that returns the attached dictionary
directly. The method implementation and the case of a missing dictionary
are outside this theorem.

## Denial policies

A policy proposition describes outcomes under arbitrary denials. It belongs
at the root of a symbolic lemma. Its subject is typechecked as a call returning
`Result(a, CapError)`. The call is never executed.

```march
@[lemma]
@[symbolic]
fn file_copy_denial(src : String, dest : String)
  : {Unit | denial_propagates(File.copy(src, dest),
              "IO.FileRead", src, "IO.FileWrite", dest)} do () end
```

For every source and destination this proves two cases.

1. Deny the read. The caller receives the exact error and no write check or
   file operation occurs.
2. Grant the read and deny the write. The caller receives the exact write
   denial and no file operation occurs.

The checker follows resolved March bodies. It checks the permission names,
targets and order, and uses the error branch of the Result `let?` rule.
It allows effect-free target construction and follows tail calls or helpers
whose errors propagate through `let?`. Unknown calls, recursive prefixes,
earlier effects and discarded errors fail the proof. The trusted boundary
includes `Authority.check` as the permission decision point and the runtime
implementation of Result binding. The theorem leaves the all-granted path
unspecified. See the [policy lemmas](../stdlib/denial_laws.march).

## Public function coverage

Count a public runtime function once when an admitted value or domain-specific
behavior theorem applies it directly to distinct, independent theorem parameters.
For example, `List.map(xs, f)` qualifies in the theorem above. A singleton list,
a constructed prefix with an arbitrary tail, a supplied lambda or a repeated
argument restricts the inputs and receives no credit for that application.
Closed reductions, operation checks and ambient-state independence are excluded.
Review the property itself as well. The syntactic argument check cannot establish
that a theorem makes a substantive claim or that its guards are appropriate.

Run `python3 scripts/stdlib-law-coverage.py --json` to inspect the qualifying
lemmas for each function in `covered_by`. The manifest records all admitted
lemmas, including supporting lemmas and closed examples.
