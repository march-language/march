`[P3]` - [ ] **`from_json` resolved by the result type: interpreter and compiled code disagree on what is accepted.**

Filed 2026-10-12 by the interpreter-vs-compiled differential sweep (group V).
Related to, but not the same as,
`2026-10-03-derive-json-same-short-name-two-modules.md`.

**1. A primitive target.** `specs/lang/types/accept/t142_json_ordinary_type_in_cap_module.march`:

```march
let n : Int = from_json("1")
```

typechecks. Interpreted it fails at run time (`from_json: cannot determine
target type from JSON value`); compiled it is rejected after typechecking
(``error: `from_json` (called from `main`) is not a function in scope and not
a runtime builtin``). Neither runs it. Either the typechecker should reject
a `from_json` whose target has no `JsonFrom` impl (and whose argument is a
`String`, not a `Json` value), or both backends should decode it.

**2. Several derives in one module, target fixed only by later use.**
`test/stdlib/test_derive_json_multi.march` (three `derive Json` types in one
module; `match from_json(pj) do Ok(p2) -> … p2.x …`) prints all three
round-trips interpreted (the interpreter picks the decoder from the JSON
shape) but does not compile:

```
error: ambiguous interface-method call to `from_json`: 3 implementations are
in scope (JsonFrom$Shape.from_json, JsonFrom$Color.from_json,
JsonFrom$Point.from_json) and the call site's types do not determine which one
applies.
```

The compiled rule is the documented one (dispatch on the result type); the
interpreter's shape-guessing accepts programs compiled code rejects. Decide
which is the language rule (specs/2026-07-31-json-from-json-dispatch-design.md)
and make the other backend match; the test file should then state its target
types.

## Decision (2026-11-23, owner)

The compiled rule is the language rule: `from_json` dispatches on its inferred result type,
and a later use that fixes that type counts. When inference leaves the target unresolved, or the
target is a primitive type, it is a type error. Delete the interpreter's guess from the JSON
shape. Update `specs/lang` (regenerate `docs/`), move `t142` to the reject corpus if it no longer
typechecks, and state the target types in `test/stdlib/test_derive_json_multi.march`.

## Blocker found 2026-12-15

The decision says an unresolved target is a type error. The stdlib has a
generic call whose target is only fixed by each caller:
`stdlib/json_stream.march` `typed_events` (behind `JsonStream.each_typed`)
calls `from_json(v)` and passes the result to a callback, so at the call
site the target is a type variable. The capability sweep that records the
dispatch (`check_json_cap_sites`, `lib/typecheck/typecheck_caps.ml`) stays
silent on an unsolved result on purpose, for this kind of helper. Making
"unresolved" an error rejects that stdlib function. Needs a decision first:
either a `from_json` inside a polymorphic function dispatches per
instantiation (a mono-time rule), or `each_typed` takes the decoder as an
argument, or generic helpers are exempt from the error.
