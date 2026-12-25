`[P2]` What stops lemmas on SIMD, Random, UUID, CRDTs and the rest of BigInt (2026-12-24)

Found while adding proofs for bug-prone stdlib loops
(`specs/progress/2026-12-24-stdlib-proofs-for-risky-loops.md`). Measured with
`march --check --stdlib-source --reflect-report stdlib/<m>.march`.

| Module | Reflected | First blocker |
|---|---|---|
| `Simd` | 0 of 142 | every function is a wrapper over a `simd_*` builtin the logic does not know (R6); 15 are `impl` methods (R1) |
| `Random` | 0 of 29 | `int_and`, `int_or`, `int_shr`, `int_shl`, `int_xor` are not in the logic (R6) |
| `UUID` | 7 of 30 | `char_to_int`, `string_slice`, bitwise builtins |
| `Crypto` | 2 of 25 (before this work) | string builtins, `stdlib_sha256` / `stdlib_sha512` |
| `Base64` | 2 of 12 | `base64_encode` / `base64_decode` builtins |

## Wanted

1. **Bitwise builtins in the logic.** *Done 2026-12-24*
   (`specs/progress/2026-12-24-refine-int-builtins-in-logic.md`; what remains is in
   `2026-12-24-refine-int-builtins-limits.md`). The original note: `int_and`, `int_or`, `int_xor`, `int_shl`, `int_shr`, and
   `int_mod` / `int_div` with a non-zero divisor. Even bounds-only axioms would do
   (`0 <= int_and(x, m) <= m` for `m >= 0`). That opens `Random`: `mask32` stays below 2^32,
   `next_int` is in `[0, 2^52)`, and `Random.range(rng, lo, hi)` returns a value in `[lo, hi]`
   on all three branches. `lo + int_mod(raw, hi - lo + 1)` in `[lo, hi]` for `raw >= 0` was
   tried and is `unreflectable-predicate` today.
2. **SIMD.** A lemma cannot say anything about a lane operation. The honest check for these is a
   differential test of each `Simd` function against a scalar reference, not a proof. If proofs
   are wanted, the lane builtins need a model (a vector as a fixed-length list).
3. **A reflected function may not call `panic`** (R4), even on a branch its precondition rules
   out. This blocks `List.last`, `List.minimum_int`, `List.maximum_int`, `Random.remove_nth`
   (and with it "`shuffle` returns a permutation").
4. **Int-recursive functions in predicates.** `base_pow(n) = if n <= 0 do 1 else 10000 *
   base_pow(n - 1) end` reports `reflected unfold`, but a theorem that names it is
   `unreflectable-predicate`, and a lemma that calls it is `invalid_lemma` (L3, "not
   reflected"). The two reports disagree. This blocks `BigInt.mul_digits`
   (`value(shift_left(a, n)) == value(a) * base_pow(n)`), and so the public law
   `to_integer(mul(a, b)) == to_integer(a) * to_integer(b)`.
5. **A lemma's recursive call with an argument bound by `let` to arithmetic gives no fact.**
   `let c = (y + carry) / 10000` then `lemma(yr, c, …)`: the call is accepted, `assert c ==
   (y + carry) / 10000` proves, but the induction hypothesis is not available. Worked around
   with the reflected helpers `limb_carry` / `limb_low`. A `/` directly in a lemma argument is
   `lemma_argument_impure`.
6. **A parameter refinement that relates two list parameters through a reflected call is not
   assumed.** `b : {List(Int) | value_above(_, 0) <= value_above(a, 0)}` did not give the
   hypothesis inside the lemma; the same condition on an `Int` parameter did
   (`borrow : {Int | _ == 0 && value_above(a, 0) >= value_above(b, 0) + _}`).
7. **`BigInt.add` / `sub` / `compare`.** `compare_digits` still loops in nested functions
   (`length`, `reverse`, `cmp_lists`). Lift them, prove `compare_digits(a, b) > 0` implies
   `value(a) > value(b)` for normalized well-formed lists, and the public law
   `to_integer(add(a, b)) == to_integer(a) + to_integer(b)` follows from `value_add_digits` and
   `value_sub_digits`.

## Concurrency modules (same survey)

| Module | Reflected | First blocker |
|---|---|---|
| `CRDT` | 3 of 44 | `Map.empty`, `Map.get_or`, `Map.merge_with`, `Map.fold` are not reflected |
| `VectorClock` | 0 of 10 | the same `Map` functions |
| `RingBuf`, `Scheduler`, `Task`, `Parallel` | 0 | builtins and effects |
| `Swim` | 5 of 12 | `Membership.get`, `Map.entries` |

8. **`Map` in the logic.** The laws that matter most for convergence are the merge laws of
   `GCounter`, `PNCounter`, `ORSet`, `LWWRegister` and `VectorClock.merge`: commutative,
   associative, idempotent. All go through `Map.merge_with`. They need `Map` modelled in
   predicates (a finite map with `get_or` and a pointwise `merge_with`), not only its `keys` set.
9. **A type name declared in more than one module cannot appear in a predicate.** `Swim.State`
   clashes with `DistSupervisor.State` and `SwimDriver.State`, so `on_ack(on_ack(s, a), a) ==
   on_ack(s, a)` is `refinement_unchecked`. The Swim laws are stated on `Option(Probe)` for this
   reason. The checker should resolve the type by module.
10. **A `let` bound to a record field is not linked.** `let owed = l.owed` then
    `Deque.size_push_back(owed, ok)` gives the lemma nothing, and `l.owed` as a lemma argument is
    `lemma_argument_impure`. This blocks `line_size(line_answer(l, ok)) == line_size(l)` in
    `NodeQueue`. Field access on a call result (`f(x).n`) is also a syntax error in a predicate.

## Actor and topology modules (same survey)

| Module | Reflected | First blocker |
|---|---|---|
| `Actor` | 1 of ~40 | spawn, send and monitor are effects |
| `Topology` | 11 of 91 | `List.member`, `List.dedup`, `Crypto.sha256`, `ClusterNode.*` |
| `Membership` | 8 of 16 | `Map.*` |
| `GlobalRegistry` | 3 of 25 | `Map.*`, `VectorClock.compare` |
| `ConsistentHash` | 2 of 13 | `Map.*`, `Crypto.sha256`; see item 14 |
| `DistSupervisor` | 8 of 9 | see item 12 |

11. **String order outside a reflected function body.** Done for bodies
    (`specs/progress/2026-12-24-refine-string-order.md`). Still skipped: a string comparison
    written directly in a predicate (`{String | _ <= low}` is `sort-conflict`) and one used as
    the condition of an `if` in a lemma body, which gives the branch no fact. Both go through
    the older translator in `refine_scope.ml`, which has no type for its operands. The
    workaround is a one-line function.
12. **A value of a record type that holds a `RemoteRef` cannot be built in a predicate.**
    `List.length(Cons(c, rest))` with `c : DistSupervisor.ChildState` is
    `unreflectable-predicate`, so `length(update_child(cs, i, c)) == length(cs)` is not provable.
    `should_restart(Permanent, reason)` is also unreflectable as a predicate although the
    function is reported reflected: `Normal`, `Killed` and `Crash` are also constructors of the
    local monitor's `DownReason` (the duplicate-name problem of item 9, for constructors).
13. **`Topology.rank` and `wants`.** The law that matters is that exactly `count` of the
    eligible nodes want a `count(n)` role, and that all nodes agree on which. It needs
    `List.member`, `List.dedup`, `List.sort_by` and the hash in the logic (the hash can stay
    uninterpreted).

14. **A tuple cannot be built in a predicate.** `sorted(Cons((h, n), t))` is
    `unreflectable-predicate`. `ConsistentHash`'s ring is a `List((String, a))`, so "the ring
    stays sorted after `ring_insert`" cannot be stated. With that, `successor` returning the
    first position at or past the key follows by induction.
15. **A guard that calls a function whose guards call a function.** With
    `supersedes(b, a) = if key_cmp(b, a) != 0 do … end` and `key_cmp` branching on
    `severity(…)`, even `supersedes(a, a)` is skipped as `reflect-fuel` at any fuel, with or
    without strings. One level of calls in a guard works. `Membership.supersedes` repeats the
    comparisons for this reason.

16. **`DateTime`.** The calendar core is proved
    (`specs/progress/2026-12-24-stdlib-datetime-laws.md`). Open: the round trip in the other
    direction (`from_timestamp(to_timestamp(dt)) == dt` for a valid `dt`), the weekday step
    through `add_days` (skipped as `reflect-fuel`), and `format`/`parse`, which need string
    contents in the logic.

17. **`int_mod`, `int_div` and `int_abs` as logic builtins: what is sound.** *Done
    2026-12-24*, as written here. The reflector's
    table (`div_ops` in `lib/refinecheck/refine_reflect.ml`) has `/`, `%`, `int_div_floor` and
    `int_mod_floor` only. `int_mod(a, b)` is the same operation as `a % b` and can be added
    with the same non-zero-divisor rule (R4). `int_div(a, b)` is `a / b` except at
    `(min_int, -1)`, where it wraps and gives `min_int`; it is sound for a literal divisor
    other than `0` and `-1`. `int_abs` wraps at `min_int` (it returns `min_int`), so it needs
    the exact encoding `if n == min_int do n else |n| end`, not "the result is non-negative".
    `DateTime` was rewritten to `%` and `/` instead (20 uses of the three remain in the stdlib).
18. **`Sort`.** Every function takes a curried comparator (`a -> a -> Bool`, applied as
    `cmp(x)` then `f(y)`), and `insertion_sort_by`'s helper captures it. A lemma cannot take
    a function (L2), and the call-site specialisation of rule R7 does not cover a curried
    lambda applied in two steps. `List.sort` on `Int` has its laws; the generic sorts have none.

Also noted: lemmas cannot take a function parameter (L2), so there are no laws about `map`,
`filter` or `fold` over arbitrary functions.
