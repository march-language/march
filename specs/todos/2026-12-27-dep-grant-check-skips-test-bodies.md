# The static dependency-grant check does not see test bodies

`check_dep_grants` (`lib/typecheck/typecheck.ml`) takes its entry points from `env.fn_refs`, and a `test`,
`setup` or `setup_all` body has no key there. So a test that calls a granted dependency beyond its grant
passes `march check`, and the call is refused when the test runs:

```march
mod T do
  needs IO.FileRead
  test "x" do
    assert Sys.load("a") == 0     -- `sys` has grant = []
  end
end
```

It is not a hole: the run-time frame refuses the operation. It is a late error where an early one is possible.

`march caps --reach` already gives each test a key (`add_test_keys`). The same call in the normal check would
report it, but adds an error to programs that pass today, and the chain must read well (`T.test "x" (line 3)`).
