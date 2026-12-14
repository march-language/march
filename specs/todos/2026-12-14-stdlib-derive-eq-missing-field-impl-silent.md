`[P3]` A stdlib `derive Eq` over a field with no `Eq` is silent, and `==` then answers wrong (2026-12-14)

In a user module, `derive Eq for Entry` where `Entry(String, Arg)` and `Arg` has no `Eq` is
`missing_impl`. In a stdlib module it is not reported when a program uses the module, since
the stdlib's own diagnostics are not shown; only `march --check stdlib/<file>.march` shows
it. At run time the interpreter's derived `==` then returned `false` for two equal
`Authority.CapEntry("IO.Mut", Authority.Names(["a", "b"], ["w."]))` values.

Two parts:
- A gate: something in CI should typecheck the stdlib on its own and fail on any error
  (today `march --check stdlib/json.march` also shows three `non_tail_recursion` errors).
- Why `==` returned `false` rather than failing: find what the derived `eq` dispatches to for
  a field type with no impl.
