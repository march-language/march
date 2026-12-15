# Toml and Yaml parsing use no stack per level

**Done 2026-12-14.** In a debug build (`--opt 0`) on a green thread, `Toml.parse` and
`Yaml.parse` overflowed the stack below their 512-level nesting limit (PR #1514): TOML arrays
at 511 levels (valid or not), inline tables at 510, YAML flow sequences and mappings at 511,
and YAML block mappings at about 250. Release builds were fine.

**Cause.** Each nested collection was parsed by a recursive call: TOML `parse_value ->
parse_array -> parse_value`, YAML `parse_flow_value -> parse_flow_seq -> parse_flow_value` and
`parse_block -> parse_block_map -> parse_block`. Unoptimized frames are several times larger.

**Change.** The same shape as `Json.parse`'s fallback parser
(2026-12-14-json-parse-debug-build-stack.md): the collections still open are kept in a list,
innermost first, and the functions only tail-call each other, so they compile to one loop at
any `--opt` level.

- `stdlib/toml.march`: `parse_value_go`, `open_array`, `open_inline`, `close_value` over
  `TomlOpen`; scalars moved to `parse_scalar`.
- `stdlib/yaml.march`: flow collections through `flow_value_go`, `flow_open_seq`,
  `flow_open_map`, `flow_close` over `YamlOpen`; block collections through `block_go`,
  `block_map`, `block_seq`, `block_close` over `YamlBlockOpen`. `parse_flow_seq`,
  `parse_flow_map` and `parse_block` remain as entry points.

Depth counting, results and error messages are unchanged. TOML dotted keys and table headers
still recurse once per segment; they stay within the limit in debug builds (511 segments
parse).

**Checked.** A new `--opt 0` parity test parses each former crash at the limit in a task; the
existing limit test, the stdlib suite, doctests and the `shell_link` golden are unchanged.
