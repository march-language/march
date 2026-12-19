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

## Fixed (2026-12-19)

`strip_extension` (`stdlib/path.march`) now asks `extension` and returns the path unchanged
when it is `""` (no dot, a leading dot, a trailing dot, `.`, `..`, `a/..`). Otherwise it cuts
`len(ext) + 1` bytes off the path itself, before any trailing `/`, so the directory part is
never rebuilt: `/a.txt` is `/a`, `./a.txt` is `./a`, `a//b.c` is `a//b`, `a/b.txt/` is `a/b/`.
Before, `a/b.txt/` gave `a/b` and `a//b.c` gave `a/b`.

Tests: `test/stdlib/test_path.march`, describe "Path.strip_extension".
