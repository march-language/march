`[P3]` Test-failure reports: follow-ups (from specs/progress/2026-11-05-test-failure-reports.md).

- **Panic location.** A panic in a test body points at the `test "..."` line, not the line
  that panicked. The interpreter knows the line (its frame stack). Compiled code records a site
  only for `panic` / `todo` / `unreachable` (`march_panic_site`), not for a division by zero, a
  match failure or a runtime check. Pointing at the panic line needs a site for every
  runtime panic on the compiled side, or the two backends would print different reports.
- **Strings inside a property's input print unquoted** (`s = hello`). `Check` is generic and
  prints with `to_string`, which leaves a top-level String bare. The assert path quotes a
  String operand because it knows the type statically.
  Checked 2026-12-15: it is not only the top level. `to_string` and generic `show` print a
  String bare at every depth on all three backends (`["a"]` prints `[a]`, `(1, "a")` prints
  `(1, a)`), so wrapping the value in a list does not help. A fix needs a quoting `inspect`
  builtin in the interpreter, the C runtime and `march_runtime.mjs` (see the
  `compiler-builtin` skill), used by `property_report` in `stdlib/check.march`, the one writer
  of this report.
- **Custom `Show`.** The differ reads printed forms back. A custom `show` that prints
  something it can't parse is compared as one leaf: correct, but the caret marks the whole
  value.
- **`--explain` pages** for `assert_failed` / `property_failed` / `test_panicked`. A page's
  pointer prints once per process, so the interpreter would print it once and a compiled binary
  under every report (its header is rendered per assert at compile time). Adding pages needs the
  pointer suppressed for these codes first.
