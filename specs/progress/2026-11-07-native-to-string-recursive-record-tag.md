`[P3]` Native `to_string` prints `#<tag:0>` for a recursive record inside a list.

Found 2026-11-07 reviewing `fix/js-test-runner-gaps`. With no `Show` impl,

```march
type Node = { v : Float, kids : List(Node) }
println(to_string({ v: 1.0, kids: [{ v: 2.0, kids: [] }] }))
```

prints `{ kids: [{ kids: [], v: 2. }], v: 1. }` interpreted and on `--target js`, but
`{ kids: [#<tag:0>], v: 1. }` from a `--compile` binary. A non-recursive record in a list
(`type Q = { ps : List(P) }`) prints correctly natively, so the constructor-descriptor renderer
(`Llvm_ctor_desc`, `march_extras.c`) loses the descriptor when the element type is the record
being described. Fix it there and pin it with an interp/native/JS parity case.

## Fixed (2026-12-13)

Cause: a recursive record reaches a `to_string` call site unrolled one level, with the
recursion cut by a type variable. `{ v: 1.0, kids: [...] }` has the static type
`{kids: List({kids: List(_), v: Float}), v: Float}`, not `{kids: List(Node), v: Float}`.
`declared_record_id` (lib/tir/llvm_ctor_desc.ml) compared field types exactly, so it missed
`Node`, and the call site used a structural row whose `kids` was the bare `List` with an
untyped element: `#<tag:0>`. An `Option` of the record itself had the same problem
(`type Chain = { n : Int, next : Option(Chain) }` printed `next: #<tag:0>`).

Fix: when no declared record matches exactly, `declared_record_id` matches recursively. A
nested record matches a declared record name whose fields match it, and a type variable
matches anything. It takes the result only when exactly one declared record matches, so the
wildcard never chooses between two records.

Test: `test/native/to_string_structural.march` gains both shapes (interpreted and compiled
against one `.expected`). Its refine-audit line is unchanged.
