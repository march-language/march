# Int builtins in the logic: what is still out of reach

Logged 2026-12-24, after `specs/progress/2026-12-24-refine-int-builtins-in-logic.md`.

1. **A record literal whose field names two record types share is not reflected.**
   `Random.next_raw` builds `{ s0, s1, s2, s3 }`; `Gen.GenRng` declares the same fields as
   `Random.Rng`, so `Refine_reflect.record_of_fields_inst` finds two candidates and declines.
   Records are structural for the typechecker and nominal in the logic. This blocks the
   end-to-end laws `next_int(rng)` is in `[0, 2^52)` and "the three summed state words stay
   32-bit" (both proved in a scratch module with unique field names). The laws are stated
   on the helpers `out_word` and `join52` meanwhile. A fix has to give one structural record
   type one sort everywhere, named references included.
2. **`int_and` of two unknown values is bounded only.** No bit-level reasoning: `int_xor(x,
   int_shr(x, 15))` stays below `2 * x`, not below `2^32`. So "every state word of `Random`
   stays 32-bit" and the `mix32` range are not provable. A bit-vector encoding of masked
   values would do it; it is slow in z3 when mixed with integer arithmetic.
3. **`Random.range` itself is not reflected**: it calls `int_wrapping_sub`. (Its `panic` on
   `lo > hi` stopped blocking on 2026-12-25, see `2026-12-25-reflect-partial-limits.md`.) The wide branches (`range_wide`, `range_full`) retry until a draw
   fits and have no termination metric. Their accepted value is in range by the `if` that
   accepts it; nothing states it.
4. **`int_wrapping_add` / `int_wrapping_sub` / `int_wrapping_mul` are not in the logic.**
   Sound encoding: the exact result when it fits in 63 bits, an unknown value otherwise.
5. **`UUID`, `Hamt` and `Map`.** `Hamt.hash_slot`, `bitmap_has` and `bitmap_rank` are
   reflected now. A proof that `Map.get` after `Map.insert` finds the value needs
   `bitmap_rank(set(b, i), j)` in terms of `bitmap_rank(b, j)`, which is a popcount fact the
   bounds do not give. This is the first step of proving `Map` instead of assuming it; the
   CRDT and `VectorClock` merge laws wait on it (item 8 of
   `2026-12-24-lemma-blockers-bitwise-simd-map.md`), and on a lemma that can take a function
   (`Map.merge_with`).
