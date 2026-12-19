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
