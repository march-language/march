# `forge bench --json` prints JSON and nothing else

**Landed:** 2026-12-29.

`forge bench --json` is for CI, but its stdout often did not parse:

| On stdout before | Now |
|---|---|
| each benchmark's own output, before the array | stderr |
| what the compiler prints on stdout | stderr |
| `[ffi.rust] cargo build ...`, and cargo's output | stderr |
| `no benchmarks found ...`, when there was nothing to run | `[]`, and the sentence on stderr |
| a name that is not ASCII as `"caf\195\169"` | `"café"` |

Without `--json` nothing changes.

`forge/lib/cmd_bench.ml` points its stdout at stderr while it prepares,
compiles and runs (`aside`). `forge/march/cmd_bench.march` adds ` >&2` to the
two commands it starts.

The last row was OCaml's `%S`, which is not a JSON string. `forge licenses
--json` had the same fault for names and licenses. Both now use
`Json_text.quoted` (`forge/lib/json_text.ml`) and `ForgeText.json_quoted`
(`forge/march/text.march`).

`forge/test/test_forge_march.ml` reads the stdout of every `--json` run with a
JSON parser, among them a project with a Rust crate and a stand-in `cargo`.
Of 10 deliberate breaks of the March code, all fail the test.
