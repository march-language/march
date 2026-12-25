# Lemma proofs: three places where the checker needs a hand-written step

Logged 2026-12-25, found while proving `stdlib/msgpack.march`. None is unsound; each costs
proof lines and the reported reason does not say what to do.

1. **A nested pattern in a lemma's `match` gives the shape of the first level only.** In the
   arm `Cons(_, Cons(_, Nil)) -> ()` a call `count(rest)` is not unfolded past the first
   `Cons` (`reflect-fuel`, whatever `with fuel` says). Writing one `match` per level, and one
   `assert count(r1) == 1 + count(r2)` per level, proves it
   (`Msgpack.int_value_consumes`).
2. **A solver "unknown" on integer arithmetic is reported as `unreflectable-predicate`.**
   `from_int64(lo8(int_shr(n, 56)), ..., lo8(n)) == n` is in the fragment and true; z3 does
   not decide it in one query, and neither a conjunction of four byte facts that each prove
   alone. The proof needs one `assert` per byte and a split into a high and a low word
   (`Msgpack.int64_split_join`). The reason should be `solver-undecided`.
3. **A `match` expression in a theorem is not read** (`unreflectable-predicate`), so a law
   about the head of an encoded list needs a `ghost pfn` that does the match
   (`Msgpack.int_from`, `size_from`, `first_byte`).
