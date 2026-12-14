`[P2]` `Process.read_line` splits a line longer than 4095 bytes into several lines.

From a downstream report ("Process.read_line has a fixed 4 KB buffer").
`march_process_read_line` (runtime/march_runtime.c) reads with
`fgets(buf, 4096, fp)`: a longer line comes back as several "lines", none of
them reporting that it was cut, which silently corrupts line-oriented
protocols with a child process.

Done when: a line of any length comes back whole (read with `getline` into a
growing buffer), compiled and interpreted alike, with a test over a line
longer than 4096 bytes.

## Done 2026-12-13

`march_process_read_line` reads with `getline` into a malloc'd buffer it frees
after copying the line into its string. The interpreter (`input_line`) was
already whole-line. Test: the same `test/test_codegen.ml` case, a 10000-byte
line (compiled before the fix: three lines of 4095, 4095 and 1810 bytes).
