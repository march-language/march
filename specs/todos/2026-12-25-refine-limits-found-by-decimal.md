# Refinement checker limits found while proving Decimal

Logged 2026-12-25, after `specs/progress/2026-12-25-decimal-value-model-laws.md`.

## Still blocked in `stdlib/decimal.march`

1. **`div` and `div_round` are not reflected**: `div` calls `panic` on a zero divisor (R4), and
   `div_round` calls `div`. Wanted laws: the quotient truncates toward zero
   (`|a * 10^p - q * b| < |b|` at a common scale) and `div_round` is within half a unit.
   `round_coef_half_up` already covers the rounding half of `div_round`.
2. **`from_string`, `parse`, `to_string`** go through `string_chars`, `string_to_int` and
   `int_to_string`, which are not in the logic. The round trip
   `parse(to_string(d)) == Some(d)` cannot be stated.
3. **Overflow.** Every Decimal law is about mathematical integers. Nothing says when `align` or
   `mul` overflows `Int` (a compiled program stops with "attempt to multiply with overflow").

## Checker limits

4. **The solver budget of a reflected query is small for products of unknowns.** A reflected
   query runs with `rlimit 50000`. Two valid goals in this work came back `unknown` there and
   `unsat` at `rlimit 200000` (replayed from `MARCH_REFINE_Z3_LOG`); several more failed the same
   way and were not replayed. The report says
   `reflect-fuel` for them, which points at unfolding when the cause is the budget. What worked:
   pass each product to a helper lemma as its own refined parameter
   (`mul_regroup(x, y, p, q, xy : {Int | _ == x * y}, ...)`) so the fact comes back in the
   caller's own terms; put the cheap facts before the nonlinear ones; scope helper facts with
   `assert ... by`. A proof can also pass when the file is checked directly and fail when it is
   loaded as stdlib (`round_within_half_unit` did, until it was split into smaller steps), so
   check both before trusting a proof: the manifest is written in the second mode.
5. **`@[opaque]` gives no uninterpreted symbol.** An opaque function in a predicate is
   `unreflectable-predicate` unless the proof reveals it, and `reveal` refuses a recursive
   function. So there is no way to keep `ten_pow` in a theorem while hiding its unfolding from
   the queries that do not need it, which is what item 4 wants.
6. **A division in the argument of a refined lemma parameter is `unreflectable-subject`.**
   `sq(b, e / 2)` with `k : {Int | _ >= 0}` gives no facts (`lemma_unproved_call`), also with
   `int_div(e, 2)`; through a `ghost let` it is `unconstrained-subject`. `e / 2 >= 0` as a theorem proves. Worked around by dropping the
   refinement where the law holds without it (`pow_model_square`).
7. **`int_mod(c, d)` with an unknown `d` is `unreflectable-predicate` when written in a
   predicate**, while `c % d` and a reflected function whose body is `int_mod(c, d)` are both
   accepted (with `d : {Int | _ > 0}`).
8. **A refinement on a lemma's datatype parameter was not usable after `match`.** With
   `d : {Decimal | scale(_) >= 0}`, `places : {Int | _ < 0}` and `match d do Decimal(coef, sc)`,
   `assert sc == scale(d)` proved and `assert sc - places > 0` was `solver-undecided`. Stated as
   `if scale(d) >= 0 do ... else true end` in the theorem instead. Not root-caused.
9. **A ghost function named like a builtin is reported late.** `ghost fn int_pow` passed
   `march --check stdlib/decimal.march` and `dune build @stdlib/all`; the `ghost_misuse` error
   only appeared when a program that uses the stdlib was run. The check should fire when the
   file is checked.
10. **The `private_constructor` hint can suggest a ghost function.** `public_fns_for`
    (`lib/typecheck/typecheck_env.ml`) lists public functions that take the type and return
    something else; a `ghost fn at_scale(d : Decimal, s : Int) : Int` became "Read one with
    `Decimal.to_string`, `Decimal.at_scale` or ...", although a program cannot call it. The
    ghost function is named `scaled_to` so that it sorts after the real readers; the hint should
    skip ghost functions.
11. **A library's proof obligations that reach an `Int`-recursive function are skipped.** With
    `stdlib/list.march` as the entry (`--stdlib-source --refine-report`), a precondition or an
    `assert ... by` goal inside a Decimal lemma was `unreflectable-subject` /
    `unreflectable-predicate` whenever its term went through `ten_pow` or `pow10_go`, although
    the same obligation is proved with `decimal.march` as the entry and the lemma is admitted
    from the manifest. 22 such rows; the proofs were rewritten to have none (see "Shape of the
    proofs" in the progress note). DateTime's loop lemmas show the same rows. An admitted
    lemma's body should not be walked, or these loops should be reflected for it.
