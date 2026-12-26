# Reflecting functions that can panic

**Done 2026-12-25.** Branch `claude/reflect-partial-functions`, on top of
`claude/int-builtins-in-logic`.

## What changed

Rule R4 used to refuse a function that calls `panic` (or `todo`, `unreachable`, `exit`) or has
a runtime `assert`. Such a function is now reflected, with **no equation on a path that
stops**. `MARCH_REFLECT_PARTIAL=0` restores the refusal.

In the stdlib this reflects `List.head`, `tail`, `last`, `nth`, `minimum_int`, `maximum_int`
and `Random.remove_nth`, plus `Prelude.head`, `tail`, `unwrap`, and `Array.lst_last`. (The task counted 128 + 44
blocked functions. Most of the 44 "has a runtime `assert`" rows are lemmas, whose row in the
report is unchanged: a lemma returns `Unit` and is never reflected. Most of the others are
blocked by a second rule behind R4, usually R6 or R8.)

## Design

The logic's functions are total, so a reflected partial function needs a defined meaning.
The meaning chosen: **the function as it runs, and any value at all where it stops.** Every
equation given to the solver must be true of the function as it runs. Then the real function
is a model of all the equations, so nothing false follows from them, and at an input where the
call stops no equation says anything about its value.

A reflected body is already a list of guarded cases, one per path, with no default case
(`Refine_reflect.tr_case`). That is the same shape R5 and the division rule rely on, so the
change reuses it:

1. **A path that stops is a case with no equation.** `tr_case` gives it the result
   `panic_result`; `finalize_partial` drops it. A `let` whose right-hand side stops ends the
   path. What `panic(..)` is given is not translated, and calls inside it do not block
   (R6 only; an effect or a function value there still blocks).
2. **A runtime `assert c`** puts `c` in the guard of every case after it.
3. **A statement that only checks** (`if bad do panic(..) else () end` followed by more code)
   splits the path the same way (`tr_check`).
4. **A call of a function that can stop, evaluated on a path, guards that path.** For each
   such callee `g` the pass computes `D_g`, a closed condition over `g`'s parameters under
   which `g` is known to return: its parameter refinements, and one of its returning cases
   holds together with `D` of every such call on that case. A call back into a function whose
   `D` is being computed has none, so for a recursive `g`, `D_g` covers only the inputs `g`
   answers without recursing. `D` is a sufficient condition, never more. An equation of `f`
   whose path evaluates `g(a)` gets the guard `D_g(a)`; with no `D`, the case is dropped.
   A `let y = g(a)` whose `y` is never used still counts: `tr_case` leaves a mark
   (`ev_mark`) on the path, because the term would otherwise vanish from the case.
5. **The one exception: a case whose result IS the call**, `f(x) = g(a)`, is kept without the
   guard. Where `g(a)` stops, `f(x)` stops too, and the equation only relates two values no
   program sees. Starting from an input where `f` stops, a chain of such equations ends at a
   stopping path, which has no equation, so every value is still possible there: no fact
   about a call that stops is provable. Without this exception the recursive arm of
   `List.nth` and `List.last` would have no equation and no law about them could be proved
   by induction (the user has no way to state "`nth(t, n - 1)` returns").

### Why the callee guard is needed (the unsound alternative)

Leaving callees unguarded ("give `f(x) = 5` even where the `let _ = g(x)` before it panics")
is consistent on its own, but the facts the program-side checker used to accept `f` may not
hold there. A call in program code gets the callee's **declared contract** for its result,
which is right because code after the call runs only if it returned. A termination metric
proved from such a fact is not a fact of the logic: with
`fn boom(x) : {r : Int | r > x && r < x} do panic(..) end`, everything after `let y = boom(n)`
is provable, including a "decrease" for `f(n) = f(n) + 1`. Guarding the path with `D_boom(n)`
(which does not exist, so the case is dropped) closes this. The same reason gives the lemma
rule below.

### Where totality is still required

- **Lemma bodies (L2).** A function that can stop may appear in an `assert`'s predicate and
  in the theorem. A call anywhere else in a lemma or an `assert .. by` block is
  `invalid_lemma`: "calls boom, which can panic, outside an `assert`". Otherwise
  `let y = boom(0)` would put `boom`'s contract, `false`, in scope.
- **`@[measure]`.** A measure may be given its equations as quantified axioms, which know
  nothing of these guards. A measure that can stop keeps `R4:calls panic`; one that calls a
  function that can gets `R4:calls f, which can panic`. Both are `invalid_measure`.
- **A function that takes functions** (specialised per call site) keeps the R4 refusal for
  its own `panic`/`assert`. A specialisation that calls a function that can stop is guarded
  like any other template.
- **`impl Eq` methods**: an `eq` that can stop still makes `==` at that type opaque.
- The prelude's `panic`, `todo`, `unreachable` wrappers are the builtins themselves and are
  not reflected.
- **A `Float` in the signature** (a parameter or the result, at any depth) keeps the R4
  refusal. With `Stats.min_val` reflected, z3 4.16 stopped answering queries at its call
  sites: `stdlib/list.march` as the entry took 2m11s instead of 13s and printed
  `solver_unavailable` (2 of 696 queries), and a 12-line user program took 4 minutes. The
  refine oracle showed it. The cause is older than this change: with
  `MARCH_REFLECT_PARTIAL=0`, a **total** reflected function over
  `{List(Float) | len(_) > 0}` does the same (item 9 of the todo). So `Stats.min_val`,
  `max_val`, `min_safe`, `max_safe` and `Random.pick_by_cumulative` are as they were. Marking
  the two `Stats` functions `@[opaque]` was tried first and dropped: it lost six
  `@[symbolic]` lemmas in `GeneralLaws` and `UnrestrictedLaws`.

### The parity net

`--reflect-parity` used to report every interpreter panic on an in-domain input as RED. For
a partial definition (`template.t_partial`) a panic is expected exactly where the definition
has no case, and that input is not compared. A panic where the definition **gives a value**
is still RED: that is the check that an equation is not asserted on a stopping path.

### A specialised call

A call of a function that takes functions (`List.map(xs, f)`) has its own definition per call
site. It can stop the program when the callee can, a function it is given can, or its lambda
calls one that can. Its caller does not count. (The first version counted the caller. The
refine oracle caught it: in `test/native/closure_scalar_abi.march`, `List.map`'s definition
inside a `main` that also calls `List.head` lost its recursive case, and two proved
preconditions became skips. Fixed, with a case in `reflect-partial`.)

## Files

- `lib/refinecheck/refine_reflect.ml`: `partial_on`, `partial_units`, `fail_call_spans`;
  `analyze` (`partial_ok`, `local_all` / `local`, the closure `partial`, the L2 and measure
  events, the report suffix `, where it does not panic`); `tr_case` / `tr_val` / `tr_check`
  (`panic_result`, `ev_mark`); `finalize_partial`; `MARCH_REFLECT_DEBUG=templates` prints
  every definition as the solver gets it.
- `lib/refinecheck/reflect_parity.ml`: `No_case`.
- `test/test_refine_partial.ml`, group `reflect-partial` (13 cases).

## Tests

`reflect-partial`:
- 9 true laws prove under a hypothesis that rules the stop out;
- 16 statements do not prove: the same laws without the hypothesis, `pos(0 - 1) == 0`,
  `pos(0 - 1) != v` for every `v`, `1 == 2` from a function whose every path panics, the
  unsatisfiable contract of such a function, a caller that discards a panicking call's value,
  a recursion whose every path stops;
- the definitions are pinned as text (`MARCH_REFLECT_DEBUG=templates`);
- the parity net reports 0 mismatches and 0 interpreter failures;
- a lemma body calling a partial function outside an `assert` is `invalid_lemma` (L2);
- `@[measure]` stays total;
- `MARCH_REFLECT_PARTIAL=0` restores `R4:calls panic` / `R4:has a runtime `assert``, and then
  none of the laws prove;
- **RED control**: `MARCH_REFLECT_PERTURB=partial-no-callee-guard` removes rule 4. Two of the
  false laws then prove and the parity net reports `INTERPRETER-FAILURE`, so the group can
  fail.

## Stdlib laws added (14)

- `List.head_opt_is_head`, `tail_opt_is_tail`, `nth_opt_is_nth`: the checked accessor agrees
  with its `Option` twin under the accessor's own contract.
- `List.head_tail_cons`, `head_is_nth`, `last_is_nth`, `head_opt_reverse_is_last`.
- `List.min_onto_le`, `max_onto_ge` (private) and `List.minimum_maximum_head`.
- `Queue.peek_front_is_head`, `Queue.peek_back_is_last`: the peeks of a non-empty queue in
  terms of `List.head` and `List.last` of its contents.
- `Deque.peek_front_is_head`, for a deque with a non-zero count and non-empty contents.
- `Random.remove_nth_head`.

`Queue` and `Deque` have no checked accessor of their own: their accessors already return
`Option`. The laws above are what the change opens there.

Each important one has a mutation test in `test/test_refine_stdlib_list.ml` (6 new), and all
14 are in the `check_file` admission lists.

## Goldens changed, and why

- `test/test_refine_reflect.ml`, "report_partial": pinned `safe` as `R4:calls panic`. Changed
  on purpose: `safe` is reflected now; the case also pins the old row under
  `MARCH_REFLECT_PARTIAL=0`.
- `test/test_refine_stdlib_list.ml`, "floor division, guarded panic ...": pinned `wrong` as
  `R4:calls panic`. It is `reflected, unfold (guard: d != 0), where it does not panic` now.
- `test/test_refine_unfold.ml`, "sound_partial": pinned that `safe` (which panics for
  `n <= 0`) is not reflected, with the warning "`safe` is not reflected". `safe` is reflected
  now. What the case protects still holds and is still asserted: `safe(0) == 0` is not
  proved. The warning is asserted under `MARCH_REFLECT_PARTIAL=0`.
- `test/test_refine_law_coverage.ml`: pinned `Range.contains`'s blocker as `R4:calls panic`
  (its `panic` on a zero step). Its blocker is now the next one, `R6:calls int_mod_euclid`.
- `test/refine/reflect/c3b_measure_effect_callee.expected`: `boom` is reflected; the measure
  `sz2` that calls it is refused with `R4:calls boom, which can panic` instead of
  `R6:calls boom, which is not reflected`. Still `invalid_measure`.
- `test/refine/reflect/h1_unit_post_panic.expected`: `bogus` returns `Unit` and panics. Its
  row's first blocker moves from `R4:calls panic` to `R8:returns Unit`; it is still not
  reflected, and the three verdict rows of the fixture (the call `need_pos(0 - 5)` after it is
  still `violated`) are unchanged.
- `test/refine_audit/corpus.baseline`, `holes.baseline`: full sweep
  (`UPDATE_SNAPSHOTS=1`, group `audit-baseline`). `(user + stdlib)` goes from 3855 to 3876
  enforced everywhere: the 14 theorems and the 7 refined parameters of the new lemmas. The
  `(user code)` lines of `stdlib_list` (169 to 186), `stdlib_queue` (29 to 31), `stdlib_deque`
  (38 to 39) and `stdlib_random` (33 to 34) move by the same lemmas. No other line moved, so
  the checker change itself changed no audit count.
- `stdlib/lemmas.verified`: regenerated. No lemma lost, 14 gained. Also regenerated from an
  empty manifest, so every stdlib lemma was re-proved with the new checker: identical file.

## The refine oracle

`scripts/refine-oracle.sh`, baseline at `3b706e17` (`claude/int-builtins-in-logic`, where this
branch starts), 724 fixtures. The check ran on **this branch's checker with the base's
stdlib**, so that the diff shows the checker change and not the 14 new lemmas (which move the
`user + stdlib` totals of every fixture).

- **RED control.** The base compiler against its own baseline with
  `MARCH_REFLECT_PERTURB=false-unfold`: exit 1, all 724 fixtures differ.
- **First check: 3 fixtures differed.** Two were bugs of this change, both fixed above:
  `native_closure_scalar_abi` (two proved preconditions became `reflect-fuel` skips: the
  specialised-call rule) and `stdlib_list` (`solver_unavailable`, 2 of 696 queries: the
  `Float` exception). The third, `native_entry_module_named_list`, had two `Stats.max_val`
  preconditions in `dataframe.march` change their skip reason; it went away with the `Float`
  exception.
- **Final check: `REFINEMENT DIAGNOSTICS IDENTICAL (13148 lines over 724 fixtures)`.**

Not run: the `monotone` gate (per-site verdicts) and the `ir` and `types` oracles. The change
is in `lib/refinecheck` only, plus lemmas, which are erased before code generation.

## Checks run on the final tree

- `test_refinecheck`: all 241 groups pass, `reflect-partial` (13 cases) and
  `reflect-stdlib-list` (the 6 new mutation tests and the admission lists) among them. Run
  group by group, four at a time: on the 4-core container the suite does not fit in
  `scripts/run-tests.sh`'s 40-minute cap.
- `scripts/run-tests.sh -q`: `errors` (595), `eval` (323), `compiler` (1685), `stdlib` (884),
  and `stdlib_march` (105): all pass.
- `scripts/gen-lemma-manifest.sh --check`: fresh, after re-proving every lemma from an empty
  manifest with the final checker.
- `scripts/check-docs.sh`: passes.
- The refine oracle, above.

Not run: `test_jit`, the LSP suites, the Slow `stdlib` tests, the `ir`, `types`,
`determinism` and `units` oracles, and the benchmarks (no code generation or runtime change).

## What stays blocked

See `specs/todos/2026-12-25-reflect-partial-limits.md`.
