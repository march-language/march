# A nested module named like a stdlib module could not call its own `pfn`s

**Date:** 2026-12-14
**Found:** while writing `test/errors/arity_mismatch_3` for
[the nested-module arity fix](2026-12-14-nested-module-under-application.md).

## What was wrong

```march
mod Main do
  mod Parser do
    pfn a(x) do x + 1 end
    fn c(x) do a(x) end       -- Module `Parser` does not export `a`.
  end
end
```

Desugar's `qualify_level` spells the bare call `a(x)` inside a nested module
as `Parser.a(x)`. The `EVar` rule in `typecheck.ml` resolves a dotted name in
this order: `env.vars`, then the module registry, then a dot-suffix fallback
to the bare name.

- A public `fn` is bound as `Parser.a` up front (pass 1,
  `prebind_mod_members`), so it resolves in the first step.
- A `pfn` is not. With a module name the stdlib does not use (`mod P`), the
  registry has no `P` and the suffix fallback finds `a`.
- With `mod Parser`, the registry loads the stdlib's `Parser`, which has no
  `a`, and that branch reports `Module Parser does not export a`, with
  suggestions from the stdlib module (`Parser.alt`, `Parser.map`).

The interpreter and compiled code already resolved these calls to the user's
module; only the typechecker refused them.

## The fix

`typecheck.ml`, `EVar`: before the registry lookup, a dotted name that
`own_module_fn` recognises as `"<cap_qual_prefix>.<f>"` for a fn `f` of the
module being checked resolves to `f`'s binding.

## Tests

Compiler suite, `typecheck`: "nested mod named like stdlib: own pfn"
(mutually recursive `pfn`s and a `pfn map`, a name the stdlib `Parser`
exports; red without the fix), and an under-application there is still an
`arity_mismatch`. Checked by hand: the same program prints the same value
interpreted and compiled.
