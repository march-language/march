# `forge cap coverage` said 0% for every project

2026-12-30. Three reasons, each enough on its own, in `forge/lib/cmd_cap.ml`:

- it listed the files with the function a build uses, which leaves out
  `test_*.march` and `*_test.march`, so it saw no tests;
- it kept functions without the name of the file's module, so `P.load` in a test
  never matched `load`;
- a call `P.load(x)` parses as a field of the constructor `P`, and it only looked
  for a field of a variable.

It also knows `use M.*`, `use Long.Name` and `alias` now. What a test file itself
`needs` is no longer listed as a capability to cover.

Found while reading the command to port it to March.

Test: `forge/test/test_cap_inspect.ml`, "coverage reaches capabilities through
modules".
