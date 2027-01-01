`forge lint`: `style/state-bounds`, a hint for a public function with an inferred bound

Inferred bounds (`specs/progress/2026-12-28-forwarded-when-bound-unchecked.md`) make a body's needs
part of a function's interface without a word in its signature. The rule reports a public function
whose scheme has an interface bound that the source does not state, and gives the text to add:
`when Eq(a)` for one bound, `[a : Eq, a : Show]` for several, or when the `when` is taken.

- `unstated_bound` (`lib/lint/lint.ml`) compares the scheme with the signature as written. Bounds on
  variables outside the function's type are left out, and so are those a stated interface `requires`.
  `Num` is left out: there is no way to write it.
- `march lint-types` prints it as `bound L C EL EC TEXT`, and the March forge prints the text as it is
  (`forge/march/lint_rules.march`), so the rule is written once. An older `forge-march` skips the line.
- Each file is checked alone, as for the other two rules that need types, so a bound from another
  module is missed: `specs/todos/2027-01-01-lint-types-check-a-file-alone.md`.

Test: `bounds a signature does not state` in `forge/test/test_lint_march.ml`. Each reported function
there has a twin that follows the advice and is not reported.
