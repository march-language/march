# `--refine-infer`: a call to a local binder is read as a call to a unit function

**Priority:** P2. **Logged:** 2027-01-02.

`Precond_infer.resolve_call` resolves a bare name by lexical module scope only.
It does not know the binders of the function it is reading. So a call to a
parameter, `total(vca)` where `total : VectorClock -> Int` is a parameter,
written anywhere in the program (the stdlib included), is resolved to a
top-level function `total` of the entry file when there is one.

`has_in_unit_callers` then says the user's `total` has a caller in the unit, so
`external_callers` is false and `--refine-infer-apply` edits the signature of a
public function without `--apply-public`.

## How it was found

`LWWRegister.merge_by(a, b, total, key, text)` in `stdlib/crdt.march` called its
parameter `total`. The `infer-apply` cases "an external-callers proposal is not
applied without --apply-public" and "a withheld external-callers proposal…"
use a program with `fn total(xs : List(Int))`, and failed:

```march
mod EX do
  fn sum_pos(xs : List({Int | _ > 0})) : Int do 0 end
  fn total(xs : List(Int)) : Int do sum_pos(xs) end
end
```

`march --check --refine-infer --refine-infer-apply` wrote
`fn total(xs : List({Int | _ > 0}))`. With the stdlib from before `merge_by`,
the same compiler refuses it (`total: refused (external-callers)`).

## What was done

The stdlib parameter is now named `weigh`, so the two cases pass. The checker
is unchanged: any stdlib or user function that calls a parameter or a `let`
binder whose name is also a top-level function of the entry file still has
this effect.

## Fix

`calls_target` should carry the set of names bound in the enclosing function
(parameters, `let`, lambda parameters, pattern variables) and treat a bare
name in that set as a local, never as a unit function.
