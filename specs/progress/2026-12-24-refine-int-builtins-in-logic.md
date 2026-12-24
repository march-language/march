# Int builtins in the refinement logic; `Random` range laws

**Done 2026-12-24.**

## What changed

`int_mod`, `int_div`, `int_abs`, `int_not`, `int_and`, `int_or`, `int_xor`, `int_shl`,
`int_shr` and `int_popcount` are translated in a reflected body (`Refine_reflect.builtin`) and
when called directly in a predicate (`Refine_scope`, through a placeholder symbol
`|r:int:<op>|` that never reaches the solver). One builder, `Reflect_state.int_term`, gives
the term for both.

- `int_mod` / `int_div` join `div_ops`: same encoding and same non-zero-divisor rule (R4) as
  `%` and `/`, including the wrap of `/` at the smallest Int by `-1`.
- `int_abs` is exact with its wrap at the smallest Int. `int_not(a)` is `-a - 1`.
- `int_and` with a constant mask `2^k - 1` is `mod 2^k`. Two constants fold. A constant
  written as arithmetic is folded first (`Reflect_state.const`, overflow-checked).
- `int_or` and `int_xor` are defined from `int_and` by `a + b == (a | b) + (a & b)` and
  `a ^ b == (a | b) - (a & b)`, which hold for two's-complement integers of any width.
- `int_shr` by a constant 0..61 is SMT `div` by `2^n` (rounds down). `int_shl` by a constant
  is `a * 2^n` when in range, else an unknown value.
- Everything else is an uninterpreted Int function (`$intand`, `$intshl`, `$intshr`,
  `$intpop`). `Refine_reflect.unfold` adds, for each application outside a quantifier, the
  bounds that hold of the 63-bit operation.

No fact was added that is false for some 63-bit input: the differential test compares every
exact encoding with OCaml's operation on 15 values (the smallest and largest Int among them)
and refuses the value one off.

## Side effect

Stdlib functions that were kept out of the logic only for a bit operation are now reflected
(`Hamt.hash_slot`, `Hamt.bitmap_has`, `Hamt.bitmap_rank`, `Random`'s generator core).

## `Random`

16 lemmas in `stdlib/random.march`. Five one-line helpers were lifted so the laws are about
code the generator runs: `out_word`, `join52`, `join62`, `sign_bit` and `span_pick`. The
sequence is unchanged (`test/stdlib/test_random.march`).

## Tests

- `test/test_refine_int_ops.ml` (group `reflect-int-ops`): true laws prove, eight statements
  that are false or only bounded do not, and the differential check.
- `test/test_refine_stdlib_list.ml`: six `Random` mutants, each rejected by one lemma, and the
  admission list for `random.march`.

## Left open

See `specs/todos/2026-12-24-refine-int-builtins-limits.md`.
