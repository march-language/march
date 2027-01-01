# `--refine-infer-apply` writes the stdlib for a moment, without `--refine-infer-stdlib`

Only `--refine-infer-stdlib` may write a stdlib file. But this command edits one, and then
puts it back:

```
march --check --refine-infer --refine-infer-apply --apply-public --refine-infer-module Decimal m.march
```

It writes the inferred `@[decreases(..)]` attributes into `stdlib/decimal.march`, checks again,
finds that the result is not the one it predicted, and reverts every edit. It exits 3 with "This
is a bug in --refine-infer". While it runs, `decimal.march` line 654 reads
`ghost @[decreases(exponent)] pfn pow_model(..)`, which does not parse.

So there are three faults:

- the metric edits do not look at `--refine-infer-stdlib`;
- the attribute goes between `ghost` and `pfn`, where the parser refuses it;
- another `march` process that loads the stdlib at that moment fails with a parse error.

The test "--refine-infer-module never writes a stdlib module without --refine-infer-stdlib"
(group `infer-cli`, `test/test_refinecheck.ml`) runs this command and compares the file only
before and after, so it passes. When the groups run in parallel (`MARCH_TEST_PROCS`, as in CI),
it can make a test of another group fail. Seen once: `reflect-ctor` 6 failed with
"Parse error in declaration" in `decimal.march`, and passed when run alone.

A fix should also make the test look at the file while the command runs, or make the staged file
read-only for a user that is not root.
