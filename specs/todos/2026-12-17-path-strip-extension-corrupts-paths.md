# `[P2]` `Path.strip_extension` corrupts some paths (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```
Path.strip_extension("/a.txt")   -- "//a",  expected "/a"
Path.strip_extension("..")       -- ".",    expected ".."
Path.strip_extension("a/..")     -- "a/.",  expected "a/.."
Path.strip_extension("a.")       -- "a",    though Path.extension("a.") is ""
```

Cause: `stdlib/path.march:175-187` builds `dir ++ "/" ++ stem` even when `dir` is `"/"`, and
has no guard for `.` / `..` or for an empty extension.
