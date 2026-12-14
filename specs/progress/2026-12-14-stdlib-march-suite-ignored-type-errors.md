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

## Fixed 2026-12-14

**Why the suite accepted it.** `test/test_stdlib_march.ml` ran the type checker on each test
file and threw the result away (`ignore (check_module_core ...)`), then ran the tests in the
interpreter. So no type error in any `test/stdlib/*.march` file it runs ever failed CI. Once
the verdict counted, 25 of the files it runs failed; `march --check` rejects the same files.

**Which is right.** Rejecting. `TestSeq.Step` and `Seq.Step` are two types. The test now
uses `Seq.Continue` / `Seq.Halt`. A second error followed: one let-bound seq was folded
with an `Int` accumulator and with a `Seq.Step(Int)` one. A `Seq` holds its folder, whose
type names the accumulator, so that is two seqs. `march test test/stdlib/test_seq.march`
also needed `needs IO.FileRead` / `needs IO.FileWrite` (its file tests); it now runs all 2585
tests.

**The suite now enforces the check.** A test file with a type error located in that file
fails its case. The 22 files that fail today are listed in
`test/stdlib/typecheck-known-failures.txt`. A listed file still runs its tests as before, and
a listed file that typechecks fails until its line is removed, so the list only shrinks.
Open work: `specs/todos/2026-12-14-stdlib-test-files-with-type-errors.md`.

Also fixed while there: `test_msgpack.march` used `List.map` for effects where the test body
must return `()` (now `List.each`), and `test_parse.march` passed `alt` a `Parser((String,
String))` and a `Parser(String)` (the shallow side is now a pair, keeping the test's point).

Checked: the suite passes (91 cases); putting the old `test_seq.march` back fails the `seq`
case with "does not typecheck", and listing `test_seq.march` fails it with "now typechecks".
