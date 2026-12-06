# LSP shows `capture_bare_callback` in a library package

Done 2026-12-05.

`march check --library` (which forge passes for a `type = "lib"` package) warns on a public
function with a bare callback parameter. The language server never set
`Capture.lint_bare_callbacks`, so the editor showed nothing until `forge build`.

`lsp/lib/analysis.ml` now sets it for the open file when the file is under `lib/` of a forge
project whose `type` is `lib`, and is not a `test_*.march` (forge leaves those out of a build).
The ref is restored after the typecheck. Test: `lsp/test/test_lsp_features.ml`,
"library package: capture_bare_callback shown" (a lib warns, the same file in an app does not).
