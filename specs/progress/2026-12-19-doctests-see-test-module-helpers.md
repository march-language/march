# `[P3]` `march test` runs stdlib doctests in the test module's scope, so a helper shadows prelude names (2026-12-19)

Found while writing the DateTime tests for the 2026-12-17 fuzz plan (Task 9).

`march test test/stdlib/test_X.march` also runs every stdlib `march>` doctest (about 2,500
of them). A top-level helper in the test module takes precedence over the prelude inside
those doctests. With

```
pfn show(dt) : String do
  DateTime.format(dt, "%Y-%m-%d %H:%M:%S")
end
```

in `test/stdlib/test_datetime.march`, the unrelated doctest of `Scope.build`
(`march> show(Scope.build("IO.FileRead", ["/srv/x"], []))`, `stdlib/scope.march`) calls the
test's `show` and fails with `Match_failure ... no branch matched the value
Ok(ScopeText(...))`. Renaming the helper (to `dt_text`) made it pass. The test file passed
`--check`, so nothing warned that a stdlib doctest would see the helper.

Expected: a doctest resolves names as its own module does (or in a scope with only the
prelude and the stdlib), never through the test file's private helpers. Where the doctests
are evaluated has not been traced yet.

## Fixed (2026-12-22)

`Eval.run_doctests` evaluated the whole merged module once, test file included, and ran
every doctest in that env (without the file's `import` lines for functions in a nested
module, an earlier fix for the same class). A doctest of a function from another file now
runs in an env built without any of the test file's declarations. The test file's own
doctests are unchanged. Building an env resets the interpreter's global tables (impls,
constructors), so doctests run grouped by scope, each env built right before its group; the
old code could build its second env in the middle of a run.

Test: `test/test_eval.ml`, `march_test_cli` "a doctest does not see the test file's
helpers" (a library doctest and the file's own, both using `show`). A test file under
`test/stdlib/` with this todo's helper passes all 2,505 doctests.
