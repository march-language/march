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

## Fixed 2026-12-14

**Why `==` answered `false`.** Not the missing field `Eq` itself. `GlobalRegistry` had a
`derive Eq for Names` over `type Names = Names(Map(...))`, and `Authority.Arg` has a
constructor also called `Names`. The interpreter finds a value's `Eq` impl from its
constructor tag (`type_name_of_value`, `find_impl_for` in `lib/eval/eval_runtime.ml`). A tag
two types declare was marked ambiguous, but the lookup still used `ctor_type_tbl`, which
holds whichever type registered the tag last. So an `Authority.Names(...)` value ran
`GlobalRegistry.Names`'s derived `eq`, whose match failed and answered `false`. In a user
program the same thing panics ("no pattern of this `match` matched").

Fix: `register_type_ctors` records each declaring type's arity per tag (`ctor_arity_tbl`). An
ambiguous tag resolves to the one type that has the value's arity. When several have it, no
impl is trusted and `==` falls back to structural equality. A tag shared with a builtin ADT
(`Some`, `Ok`, ...) keeps the old lookup, since the builtin's arity is not recorded.
Compiled code was never affected (it dispatches by static type).

**Why nothing reported the missing `Eq`.** A program that only uses a stdlib module never
sees the stdlib's own diagnostics. `march --check stdlib/<file>.march` does show them, but
nothing ran it. New gate in the compiler suite (`the stdlib has no type errors`, group
`error_improvements`): `--check-json` on `stdlib/option.march`, failing on any error located
outside that entry file (the entry's own lint-level errors, such as `non_tail_recursion`, are
applied only to an entry file and are not counted). Today it finds none.

Tests:
- `run_eval` `declarations` "interp shared ctor tag: Eq by arity": two modules each declare
  a `Wrap` constructor (arity 1 and 2) with derived `Eq`. It fails on the old interpreter
  (panic) and passes now.
- The gate passes on the current stdlib. With `derive Eq for Arg` removed, it fails with
  "<none> [missing_impl] `Arg` does not implement interface `Eq`."

## Follow-up 2026-12-14: a same-short-name type borrowed another's Eq

CI on 8d14434 (`test (macos-26, all)`) failed 5 `JsonStream` doctests that compare with `==`.
`JsonStream.Event` and `SwimDriver.Event` share the short name `Event`; 5fb529f derived `Eq`
for `SwimDriver.Event` only. A colliding type's own impl claims its qualified slot
(`SwimDriver.Event`) and the shared bare slot (`Event`). `find_impl_for` looked up a
`JsonStream.Event` value's qualified slot, found nothing, and fell back to the bare slot,
running `SwimDriver.Event`'s `eq` (false). Doctests run without the type checker, which would
have rejected `==` on a type with no `Eq`.

Fix: when the value's qualified slot is empty and differs from the bare name, `find_impl_for`
returns no impl (structural `==`) instead of the bare slot. `JsonStream.Event` and
`JsonStreamError` also derive `Eq` now, so the doctests are well-typed. Test: `run_eval`
`declarations` "interp colliding type: no borrowed Eq" (fails on the old lookup). `march test
stdlib/test_actor.march`, which runs the stdlib doctests, passes all 2464 (5 failed before).
The local check of 5fb529f missed this because the stdlib alcotest suites do not run doctests.
