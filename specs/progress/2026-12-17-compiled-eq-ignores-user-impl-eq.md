# `[P1]` Compiled `==` ignores a user `impl Eq`: structural compare instead (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```march
mod Main do
  needs IO.Console
  type Frac = Frac(Int, Int)
  impl Eq(Frac) do
    fn eq(a, b) do
      match (a, b) do (Frac(n1, d1), Frac(n2, d2)) -> n1 * d2 == n2 * d1 end
    end
  end
  fn main() do
    println(to_string(Frac(1, 2) == Frac(2, 4)))
  end
end
```

Interpreter: `true`. Compiled: `false`. Compiled only.

The stdlib is hit through `Decimal`, whose doc (`stdlib/decimal.march`, on `eq`) says the
comparison is "also available as `==`": `Decimal.from_string("1.0") == Decimal.from_string("1.00")`
is `true` interpreted and `false` compiled, and so are `!=`, `Some(a) == Some(b)` and `[a] == [b]`.
`Decimal.eq(a, b)` is `true` in both. `<` / `<=` through `impl Ord` agree in both modes.

Every form the interpreter gets right is wrong compiled: direct, through a generic
`when Eq(t)` function, inside `Some` / `Ok` / a list, through a `derive Eq` wrapper, and
`List.member`. Inside a **tuple** (`(x, 1) == (y, 1)`) the user `Eq` is ignored in BOTH modes.

Cause: the interpreter looks up the impl (`cmp_op`, `lib/eval/eval_runtime.ml`), while codegen
always emits a structural compare (`lib/tir/llvm_emit_arith.ml`, via `ensure_adt_eq_fn`).
`lib/tir/mono.ml` already routes `<` / `<=` / `>` / `>=` through the type's `Ord` impl
(`ord_helper`); `==` / `!=` have no such rule. Tuples have `impl Ord` in the prelude but no
`impl Eq`, so the interpreter falls back to OCaml structural equality for them.

Fix: Task 1 of `specs/plans/2026-12-17-stdlib-fuzz-bugs-plan.md`.

## Resolution (2026-12-18)

`Mono.rewrite_calls` routes `==` / `!=` through two new prelude helpers,
`__eq_op(a, b)` (`Eq.eq(a, b)`) and `__ne_op` (`if Eq.eq(a, b) do false else true end`),
beside the existing `Ord` rule (`__ord_lt` & co.), when `Mono.needs_eq_dispatch` says a
hand-written `Eq` impl is reachable from the operand type: the type's resolved `eq` impl
is neither derived nor a stdlib container (`List`, `Option`, `Result`, tuples), or it is
one of those and a type argument or a constructor / record field type needs it (field
types from `Kind.find_variant` / `Kind.record_fields`; a visited set cuts recursive
types). Everything else keeps the emitters' structural compare, so programs comparing
primitives or derived types emit the same IR as before. Excluded although hand-written:
the SIMD vector types (compared lane-wise by the emitter) and the stdlib's `Bytes`, whose
impl gives the structural answer but allocates two strings per `==`.

- Derived impls are recorded in `Mono.derived_impl_syms` at impl collection
  (`lib/tir/lower.ml`). The `DImpl`'s own span is the derive site, a real file; the
  interface name inside it carries the synthetic `"<none>"` file, so that is the test.
- `Mono.implicit_callees` maps `==` / `!=` to their helper, so `Dce_pre_mono` keeps it
  (`test_dce_pre_mono.ml`, "follows eq helpers").
- Prelude: `impl Eq` for 2- to 5-tuples, componentwise by `==`.
- `stdlib/list.march`: `Eq(List)` recurses as `if x == y do eq(xr, yr) else false end`,
  a tail call (`tco_loop` in the emitted IR), so a 200,000-element list compares in
  constant stack.
- Interpreter: `Eval_runtime.eq_value` compares 2- to 5-tuples componentwise through
  each component's Eq impl; `==`, `!=` and the `eq` builtin use it (tuples used OCaml
  structural equality before). A wider tuple stays structural, matching compiled and JS,
  which have no prelude impl past 5 (`specs/todos/2026-12-18-eq-tuples-wider-than-five-compare-structurally.md`).
- An impl counts only when its body is in Mono's `fn_table`. A REPL / `--jit` fragment
  has no body for a generic impl declared inside a stdlib module (`Eq$List.eq`), and
  routing through it crashed the JIT ("no `Eq` implementation for type `List`"); such
  types keep the structural compare there, so under `--jit` `[x] == [y]`, `Some`, `Ok`
  and `Decimal` still compare structurally (the hand-written, derived and tuple cases
  are fixed).
- The helpers use `Eq.eq` and `if`, not a bare `eq` / `not`: the prelude-collision check
  would otherwise reject a program's own top-level `fn not` (it did:
  `shadowed_negate_not`, `shadowed_builtin_cross_module`).

An impl that calls `==` on its own type (`fn eq(a, b) do a == b end`) now recurses
compiled, as it already did interpreted.

Verified by `test/native/user_eq_dispatch.march` (compiled, interpreted and `--target js`
against one `.expected`; before the fix: compiled and JS printed `false` on every line,
the interpreter on the tuple line), the compiler / eval / codegen / stdlib suites, and the
IR oracle against the base commit.
