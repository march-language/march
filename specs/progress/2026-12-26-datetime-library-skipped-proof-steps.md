# DateTime: three proof steps were skipped when the module is checked as a library

**Fixed:** 2026-12-26

## What was wrong

With `stdlib/list.march` as the entry (`--check --stdlib-source --refine-report`, the form the
CI skip ceiling reads), three call sites inside DateTime's own proofs were reported as skipped:

```
skip  datetime.march:1183:4  unreflectable-subject  precondition  find_month_keeps  _ >= 0
skip  datetime.march:1194:4  unreflectable-subject  precondition  find_month_keeps  _ >= 0
skip  datetime.march:1197:6  unreflectable-subject  precondition  month_sum_grows   _ >= k
```

The lemmas `find_month_keeps` and `month_sum_grows` carried a refinement on a parameter
(`rem : {Int | _ >= 0}`, `m : {Int | _ >= k}`). The callers `days_round_trip` and
`days_to_date_valid` pass `pair_b(year_of_days(days))` and `pair_a(find_month(...))`. Those terms
go through the `Int`-recursive year and month searches, which are not reflected when the module
is loaded as a library, so the precondition had no subject in the logic. With
`stdlib/datetime.march` as the entry the same three obligations were proved, and the lemmas were
admitted from the manifest, so nothing was unsound. The rows were still skips against the
ceiling.

This is item 11 of `specs/todos/2026-12-25-refine-limits-found-by-decimal.md`. That checker
limit is still open. This change removes DateTime's three rows the way Decimal removed its 22.

## The fix

The two refinements became premises of the statements:

- `find_month_keeps(y, m, rem : Int) : {Unit | rem < 0 || (...)}`
- `month_sum_grows(y, k, m : Int) : {Unit | m < k || month_sum(y, m, 1, 0) >= month_sum(y, k, 1, 0)}`

A premise needs no check at the call. The callers already have the premise as a fact
(`year_of_days_keeps` gives `pair_b(year_of_days(days)) >= 0`), so they conclude the same thing.
`days_to_date_valid` no longer needs its `if ... >= 13` around the `month_sum_grows` call.

No lemma was added, removed or renamed. No runtime code changed.

## Numbers

- Library-mode skips (`stdlib/list.march`, user + stdlib): 79 to 76. None left in
  `datetime.march`.
- The CI ceiling moves from 84 to 81, which keeps the same headroom of 5.
- Coverage audit: DateTime's own count 45 to 43 and the whole-program count 4185 to 4183,
  because two parameter refinements are gone. `test/refine_audit/*.baseline` are updated.
- `stdlib/lemmas.verified` regenerated: 3654 lemmas.

## Tests

- The mutation case "a month search that counts days from 0 breaks find_month_keeps"
  (`test/test_refine_stdlib_list.ml`) still fails the mutant, so the premise form is not vacuous.
- `dune build @stdlib/all` proves every lemma.
