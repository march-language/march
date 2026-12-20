# `[P2]` `--jit`: `==` on a List/Option/Result of a hand-written-Eq type, and on `Decimal`, compares structurally (2026-12-18)

Filed from the final review of the 2026-12-17 stdlib-fuzz PR 2 (compiled `==` dispatch,
`specs/progress/2026-12-17-compiled-eq-ignores-user-impl-eq.md`).

Compiled, `--target js` and interpreted, `==` on a type with a hand-written `impl Eq`
calls that impl, including inside `Option`, `Result` and `List`. Under the REPL/`--jit`
it still gives the old structural answer for:

- `[Frac(1, 2)] == [Frac(2, 4)]`, `Some(Frac(1, 2)) == Some(Frac(2, 4))`,
  `Ok(...) == Ok(...)` (with `Frac` as in `test/native/user_eq_dispatch.march`): `false`,
  should be `true`.
- `Decimal.from_string("1.0") == Decimal.from_string("1.00")`: `false`, should be `true`.

The hand-written, derived and tuple cases are correct under `--jit`.

**Cause:** a JIT fragment has no lowered body for a generic impl declared inside a stdlib
module (`Eq$List.eq`, `Eq$Option.eq`, the `Decimal` impl; see `Lower.lower_bodies`).
`Mono.needs_eq_dispatch` (`lib/tir/mono.ml`) therefore only counts an impl whose symbol
`has_body`; without that guard the routed call crashed the JIT ("no `Eq`
implementation for type `List`"). The guard turns the crash into the
old structural answer.

**Suggested fix:** make the stdlib's generic `Eq` impl bodies available to JIT fragments
(lower them into the JIT's prelude image, or resolve the symbols from the already-compiled
stdlib), then drop the `has_body` restriction for them.

**Test to add with the fix:** a `test/test_jit.ml` case that evaluates
`[Frac(1, 2)] == [Frac(2, 4)]` and `Decimal` equality in a fragment and expects `true`.
Before the fix lands, a case pinning that the same fragment *runs* (no unresolved-symbol
crash) documents what the `has_body` guard prevents; the review deliberately did not pin
the half-wrong `false`.

## Fixed (2026-12-20)

Two gaps, both in what Mono's `needs_eq_dispatch` could see under the JIT:

- `Lower.collect_iface_impls` lowered a stdlib-context impl's body into a fragment only
  for a generic impl at the top level (`mod_prefix = ""`). `Eq(List(a))`, `Eq(Option(a))`
  and `Eq(Result(a, e))` are declared inside `mod List` / `mod Option` / `mod Result`, so
  a fragment had no body for them. Any generic impl is now lowered, nested or not; its
  calls to module-local helpers are qualified by `direct_fn_names` (now also computed on
  this path) and bind to the prelude's compiled copies. These three impls call no helper.
- `Eq$Decimal.eq` is monomorphic and compiled into the prelude `.so`, but `has_body` only
  looked at the fragment's `fn_table`. It now also accepts a function an earlier fragment
  or the prelude compiled (`Llvm_ctx.is_repl_prior_fn`), and `Repl_jit.run_program`
  lowers under `with_prior_fns`, as `run_expr` already did, so whole-program `--jit` sees
  the prelude's names during Mono.

Tests: `test/test_jit.ml` "`==` on containers of a hand-written-Eq type and Decimal (JIT)"
(a REPL session preloading a `Frac` module: List, Option, Result and Decimal lines `true`,
an unequal list `false`; it failed before the fix) and "`==` calls hand-written Eq impls,
also in containers (ORC JIT)" (`march --jit test/native/user_eq_dispatch.march` against
its golden).

Not covered: an `impl` typed at the REPL prompt is still evaluated by the interpreter only,
so the JIT never routes through it (`specs/todos/2026-12-16-jit-repl-impl-in-module-or-at-prompt.md`,
item 2).
