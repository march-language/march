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
