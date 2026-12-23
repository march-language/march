`[P3]` Refinement checker gaps found by the stdlib laws pass (2026-11-15)

Found while adding laws to `Option`, `Result`, `Math` and `List`
(`progress/2026-11-15-stdlib-laws-pass.md`). Each is a shape the checker skips although the
fact is simple; none makes it wrong, so they are P3.

1. **A Bool-valued reflected call as an argument is `unreflectable-subject` from user code.**
   `need_eqb(true, List.is_empty(xs))` and `need_eqb(a, Option.is_some(o))` with
   `need_eqb(a : Bool, b : {Bool | _ == a})` are skipped, while `List`- and `Int`-valued stdlib
   calls in the same position translate. So a caller cannot use `Option.zip_is_some` or
   `Option.is_none_not_some` in a Bool contract; it has to go through a tag test on the
   `Option` (`{Option(T) | is_Some(_)}`).
2. **A nested call in an argument is `unreflectable-subject` where the same call through a
   `let` is not.** `need_eq(xs, List.drop_last(List.append(xs, Cons(x, Nil))))` is skipped;
   `let ys = List.append(xs, Cons(x, Nil))` then `need_eq(xs, List.drop_last(ys))` is proved.
3. **Fixed 2026-12-21.** When a lemma ends in a `with fuel(f, N) do … end` block,
   the checker proves its postcondition at each exit using the proved facts and fuel
   in scope there. The regression checks nested fuel, unproved assertions, and separate
   branches. [Lemma tests](../../test/test_refine_lemma.ml).
4. **Fixed 2026-12-21.** A scalar return contract such as
   `{Bool | _ == is_Some(opt)}` can test a generic `Option(a)` parameter.
   The checker uses the constructor facts from each match arm and makes the
   proved contract available to callers. [Regression](../../test/test_refine_stdlib_sweep.ml).
5. **Fixed 2026-12-21.** Predicates can use `if` expressions, including
   `{Unit | len(to_list(opt)) == (if is_some(opt) do 1 else 0 end)}`.
   The [regression](../../test/test_refine_stdlib_sweep.ml) checks both constructors,
   conditional caller contracts, and division in the selected branch.

6. (Fixed 2026-12-16, `specs/progress/2026-12-16-refine-audit-qualified-call-in-theorem.md`:
   a lemma whose theorem calls another module is no longer an unenforced refinement to the
   coverage audit. The six laws dropped for it have not been put back.)
7. **Fixed 2026-12-21 for reflected calls.** A lemma can test
   `is_Some(checked_div(a, b))` directly. For a generic return type, the checker
   infers the datatype from the call before resolving the constructor.
   [Regression](../../test/test_refine_stdlib_sweep.ml).
   **Resolved for nonzero steps.** `Range.first` and `Range.size` reflect
   under their nonzero-step preconditions. The checker verifies the leading
   zero guard against that precondition. See the [Range laws](../../stdlib/range.march)
   and [strict descending caller](../../test/test_refine_stdlib_list.ml).
8. (Already fixed, `specs/progress/2026-12-16-stdlib-sweep-unwrap-or-laws.md`: the
   `unwrap_or` laws of `Option` and `Result` are proved when the module is checked as its
   own entry.)

9. **Fixed 2026-12-21 for `float_abs` and `math_sqrt`.** A direct builtin
   return uses the same IEEE operation as a reflected function body. The
   [regression](../../test/test_refine_stdlib_list.ml) checks NaN, negative
   inputs, composition, false contracts, and a shadowing callback.
10. **`fp.sqrt` next to an uninterpreted function is `unknown` at any rlimit tried.**
    `sqrt(x) >= 0.0` for `x >= 0.0` is unsat in 0.2 s as a bare query, but the stage-2 form
    (`(= (sq x) (fp.sqrt RNE x))` with `sq` declared) stays `unknown` at 3M and 30M steps.
    `Math.sqrt_nonneg` was dropped for this; `sqrt_neg_nan` proves.

11. **A stdlib function named like predicate vocabulary is never reflected** (R11):
    `Deque.singleton` is set vocabulary, so `size(singleton(x)) == 1` cannot even be stated.
    The rule protects predicates from a user `singleton`; it should not stop a qualified
    stdlib function from reflecting.
12. **A call returning a list of tuples is `unreflectable-subject` at a call site**, directly
    or through a `let`: `Tuple.zip(xs, ys)` passed to `{List((Int, Int)) | len(_) <= n}`.
    `Tuple.len_zip` proves inside `Tuple` but gives a caller nothing yet.

Repro for 1 and 2: the probes `need_eqb(true, List.is_empty(xs))` and the nested
`drop_last(append(...))` above, checked with `march --check --refine-report-sites=all`.
