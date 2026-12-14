# Toml.parse and Yaml.parse: nesting limit instead of a stack overflow

**Done 2026-12-13.** Both parsers recursed once per level of nesting, with no limit.
On a green thread's stack (`main` runs on one too), each of these killed the process
with SIGBUS in the stack's guard page (main 39d101345, compiled `--opt 2`):

| Input | Parser |
|---|---|
| `a = ` + 100,000 × `[` | TOML arrays |
| `a = ` + 100,000 × `{b = ` | TOML inline tables |
| `k.k.k…` (100,000 segments) `= 1` | TOML dotted keys (`parse_key` is not tail-recursive; `set_nested` recurses per segment) |
| `[k.k.k…]`, `[[k.k.k…]]` | TOML table headers |
| 100,000 × `[` or `{a: ` | YAML flow collections |
| 20,000 lines of `k:`, each indented one more space | YAML block mappings |

`Xml.parse` was already safe: `xml_loop` keeps open elements on an explicit stack,
so deep input costs heap, not stack.

**Change.** The same 512-level limit as `Json.parse` (and `JsonStream.default_limits()`),
with the same message, `nesting deeper than 512 levels`, as a `TomlError`/`YamlError`
at the bracket, key or line that goes too deep.

- `stdlib/toml.march`:
  - `parse_value`, `parse_array(_items)` and `parse_inline_table(_pairs)` carry the
    number of tables and arrays open around the value. That count includes the
    document's own table and each segment of the key path (table header plus dotted
    key), so `a = [1]` is two levels.
  - `parse_key` reads at most 512 segments.
  - A `key = value` whose full path is longer than 512 is refused before `set_nested`.
  - A `[table]` or `[[array of tables]]` header path is refused at 512 or more segments.
- `stdlib/yaml.march`:
  - The flow, inline and block parse functions carry the number of mappings and
    sequences open around the value, counting block and flow collections alike.

There is no `parse_with_max_depth` for either module: config files have no reason to
nest 512 levels deep, and neither module had a limits API to extend.

**Tests.**
- `test/test_codegen.ml` `test_toml_yaml_parse_depth_limit_compiled`: compiled and
  interpreted output must match. It covers each crashing input above at 100,000,
  plus the last depth that parses and the first that is refused.
- `test/stdlib/test_toml.march` and `test/stdlib/test_yaml.march`, "Nesting limit": the
  limits under the interpreter, plus header + key paths that add up past 512, and flow
  inside block collections.
