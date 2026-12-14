# Json.parse: native fast path

**Done 2026-12-13.** `Json.parse_with_max_depth` (and so `Json.parse`) first calls the
builtin `json_parse_fast(s, max_depth)`, which returns `[value]` when `s` is one JSON
document the March parser would accept, and `[]` for anything else. On `[]` the March
parser runs and produces the error, so error messages are unchanged and the C code only
has to agree with the March parser on what it accepts and on the value it builds.

**Runtime (`runtime/march_runtime.c`, `march_json_parse_fast`):**
- `json_validate` checks the whole document without allocating. It keeps the open
  containers on a growable byte stack and records each string's decoded length.
- `json_build` then builds the value. It cannot fail, so no half-built value is ever
  freed: `march_decrc` does not free a cell's children.
- Both passes are iterative (green-thread stacks are small, and depth is the caller's
  choice).
- Strings are scanned 16 bytes at a time (NEON / SSE2) for `"`, `\` and control bytes.
- Numbers of at most 15 significant digits with a decimal exponent within ±22 are
  converted as `m * 10^k` or `m / 10^k` (exact operands, one correctly rounded
  operation); anything else goes to `strtod`, as `string_to_float` does.
- The cells use the `JsonValue` layout `march_json_encode_value` reads (tags in
  constructor order, Bool as i64 0/1, Number as a raw double), stamped with the
  `Json.JsonValue` type id. The result is a List rather than an Option because Option's
  representation differs between runtime sites.

**Interpreter and JS:** `json_parse_fast` always answers `[]`, so the March parser does
the work. That makes every compiled-vs-interpreted test a C-vs-March comparison.

**Checks:**
- Compiled and interpreted output identical on all 318 JSONTestSuite files and on 600
  randomly mutated documents (truncations, flipped and inserted structural bytes).
- 17,798 generated numbers compared bit for bit with `string_to_float`, signed zero
  included.
- `test/test_codegen.ml` `test_json_parse_fast_path_compiled` covers the edges of the
  grammar.
- Full codegen suite (863) passes.

**Speed** (`Json.parse` of 256 arena request bodies, 2-24 KiB, freeing included, one
core): about 107 µs → 57 µs per document. On the Bastion HttpArena app, server user CPU
per request went from about 127 to 80 µs on `/parse` and from 283 to 201 µs on `/json`.
What is left is mostly allocation and the compiled drop of the value.
