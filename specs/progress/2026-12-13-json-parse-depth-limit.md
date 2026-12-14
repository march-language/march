# Json.parse: nesting limit instead of a stack overflow

**Done 2026-12-13.** `Json.parse` recursed once per level of nesting
(`parse_value` → `parse_array` → `parse_array_elements` → `parse_value`), with no
limit. On a green thread's stack it handled 5,000 levels and crashed below 10,000:
SIGBUS in the stack's guard page, which kills the whole process. `main` runs on a
green thread too. A 10 KB request body of `[` was enough to take down any server that
parses JSON bodies (found while running HttpArena's JSON validator against Bastion:
its JSONTestSuite case `n_structure_100000_opening_arrays.json` killed the server).

**Change.** `stdlib/json.march`:
- `parse_value`, `parse_array(_elements)` and `parse_object`/`parse_pairs` carry the
  number of open containers and the limit.
- Opening an array or object at the limit returns `Err("nesting deeper than N levels")`.
- `Json.parse` uses 512, `JsonStream.default_limits()`'s depth, and the new
  `Json.parse_with_max_depth(s, n)` takes another limit.
- A bare scalar is depth 0; `[]` is depth 1.

**Tests.**
- `test/test_codegen.ml` `test_json_parse_depth_limit_compiled`: compiled and
  interpreted output must match. Cases:
  - arrays, objects and mixed nesting at 512 and 513 levels;
  - 100,000 unclosed `[` and 100,000 unclosed `{"a":`;
  - `parse_with_max_depth` at 2,000, and at 0.
- `test/test_stdlib_suite.ml` `test_json_parse_depth_limit`: the interpreter, including
  50,000 unclosed levels.
- The doctests for `parse_with_max_depth`.
- `test/native/shell_link.expected`: `parse` now calls `parse_with_max_depth` and
  `too_deep`.

**Not covered.** `Toml.parse("a = " ++ 100,000 × "[")` and `Yaml.parse(100,000 × "[")`
crash the same way (SIGBUS, stack guard page) on main 39d101345; `Xml.parse` of
100,000 `<a>` returns an Err. Those parsers need their own limit.
