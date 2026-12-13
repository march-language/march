`[P3]` `march test` rejects `test/stdlib/test_seq.march`: a local `ptype` that mirrors a stdlib type no longer unifies with it (2026-12-13)

`test/stdlib/test_seq.march` declares `ptype Step(a) = Continue(a) | Halt(a)` to put
`Seq.Step`'s constructors in scope, then passes `fn (acc, x) -> Continue(acc + x)` to
`Seq.fold_while`. Run through the CLI, it fails to typecheck:

```
march test test/stdlib/test_seq.march
-- TYPE MISMATCH --
expected `Step(Int)` but got `TestSeq.Step(Int)`. [type_mismatch]
429 |     let result = Seq.fold_while(Seq.from_list([1, 2, 3, 4]), 0, fn (acc, x) -> Continue(acc + x))
```

The `stdlib_march` suite (`test/test_stdlib_march.ml`, case `seq`) loads the same file another
way and passes, so CI stays green while the documented command (the file's own header says
`dune exec march -- test test/stdlib/test_seq.march`) fails. Seen with `origin/main`'s compiler
(cb87e37) and with the `claude/sharp-ritchie-gf7kes` branch alike.

Two questions to settle:
- Which is right? Rejecting looks correct (two distinct types that happen to share a short
  name), and then the test file should use `Seq.Continue` / `Seq.Halt` instead of a mirror type.
- Why does the suite harness accept it? Whatever it does differently hides real type errors
  in stdlib test files from CI.
