# Compiled File.exists is true for a directory

Fixed 2026-12-13. Found while checking a downstream report that `File.exists`
on a missing path crashed the test runner (exit 255); that did not reproduce
(a missing path returns `Ok(false)` interpreted, compiled and under
`--compile --test`), but this did.

`march_file_exists` returned `S_ISREG(st.st_mode)`, so a directory read
`Ok(false)` compiled, while the interpreter (`Sys.file_exists`) and the doc
("True if any filesystem entry exists at `path`, including directories") say
true. It now returns whether `stat` succeeds. `Dir.exists` remains the
directory-only test. `file_exists` has one caller, `File.exists`.

Test: `test/test_codegen.ml` "compiled File.exists is true for a directory, as
interpreted".
