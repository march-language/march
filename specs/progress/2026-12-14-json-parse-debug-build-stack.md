# Json.parse: no stack per level of nesting, in any build mode

**Done 2026-12-14.** The 512-level limit (2026-12-13-json-parse-depth-limit.md) was
sized against optimized frames. For a document the native fast path refuses, compiled
code runs the March parser to find and word the error, and that parser recursed once
per level (`parse_value` → `parse_array_elements` → `parse_value`). At `--opt 0` the
frames are larger: on a green thread an invalid body about 500 levels deep
(`"[" × 500 ++ "x"`) overflowed the stack (SIGBUS in the guard page) and killed the
process; 400 was fine. Found by running HttpArena's JSON validator against a debug
build of a Bastion app. Release builds handled the limit.

**Change.** `stdlib/json.march`: the parser keeps open containers on an explicit stack
(`ptype JsonFrame = OpenArray(acc) | OpenObject(acc, key)`). Three functions only
tail-call each other, which the compiler turns into one loop at every optimization
level (mutual TCO):
- `parse_value(s, i, stack, d, max)` reads one value; a scalar goes to `close_value`,
  `[` or `{` pushes a frame;
- `close_value(s, v, j, stack, d, max)` adds a finished value to the innermost frame
  and reads `,` or the closing bracket, or returns it when nothing is open;
- `parse_pair(s, i, acc, stack, d, max)` reads an object's `"key":`.

The checks run in the same order as before, so every `Err` message is unchanged (the
fast-path parity test compares both parsers on all of JSONTestSuite and fuzzed input).

**Measured.**
- Debug and release builds parse invalid documents at the limit, and with a raised
  limit, 100,000 levels, in a task.
- A 200,000-element invalid array parses in a debug build and on the JS backend, so
  the mutual tail calls do not cost stack per element either.
- Interpreter speed is unchanged (19.2 s vs 19.7 s on two 5,000-element documents).

**Freeing a deep value (fixed in the same change).** Dropping a value nested a few thousand levels
deep recurses, whatever made it: a hand-built `Array([Array([...])])` 5,000 deep
crashes a debug build on a green thread when freed (2,000 is fine), and about 20,000
crashes a release build. That bounds how far `parse_with_max_depth` can usefully go;
the default 512 was well inside it. Fixed in the same change
(2026-12-14-deep-value-drop-bounded-stack.md), so the doc no longer warns about it.

**Toml and Yaml (fixed in the same change).** `Toml.parse` (arrays, inline tables) and
`Yaml.parse` (flow collections) recursed per level the same way, and in a debug build
on a green thread they overflowed below their 512 limit too (`"a = " ++ "[" × 511 ++ "x"`
crashed at `--opt 0`; release was fine). See
2026-12-14-toml-yaml-parse-debug-build-stack.md.

**Tests.** `test/test_codegen.ml` `test_json_parse_depth_debug_build_compiled`: compiled
at `--opt 0`, parsed in a task, output must match the interpreter. Covers invalid input
at 511 and 512 levels of arrays, objects and mixed nesting, 512 valid and 513 levels,
and 10,000 levels with a raised limit. `test/native/shell_link.expected` names the new
functions.
