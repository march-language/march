# What test files still cannot use of each other

**Logged:** 2026-12-31. All of it fails with an error at compile time, and did before.

- **A `let` of the first file.** `ATest.base` in `b_test.march`, where `a_test.march` has `let base = 10`:
  "Module `ATest` does not export `base`" when `a_test.march` is the one the program starts from, and fine
  the other way round. Only the entry's public functions, types and constructors have qualified names.
- **A file that was not selected.** `forge test test/b_test.march` loads that file and the helpers, so its
  call to `ATest.one` is an unknown module. Loading `a_test.march` as well would run its tests too: a
  compiled test program runs every test it loaded.
- **Three files with one module name.** With `mod Tests` in three test files, the first and one more run;
  the third is dropped without a word. The build should refuse, as it does for a file that does not parse.
