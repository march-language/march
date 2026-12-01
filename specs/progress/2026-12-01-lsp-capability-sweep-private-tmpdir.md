`[P3]` The LSP capability sweep timed out when the shared temp directory was large: fixed 2026-12-01.

**Symptom.** `lsp/test/test_jsonrpc.ml` "every advertised capability answers" failed with
"march-lsp did not respond (timeout)" on a developer machine whose `$TMPDIR` held about 16,500
`.march` files. Run alone it took 43 s there and 2.8 s with a private `TMPDIR`.

**Cause.** The test opened its document directly in `Filename.get_temp_dir_name ()`. With no
`forge.toml` above a document, the server takes its directory as the workspace root
(`lsp/lib/server_state.ml` `project_root`), so `references` and `workspace/symbol` indexed
the whole shared temp directory, up to the walk's file cap.

**Fix.** The sweep creates a fresh, empty directory with `Filename.temp_dir`, puts its
document there and removes it afterwards. With 5,000 copies of `stdlib/list.march` in
`TMPDIR` the test went from 76 s to 5.7 s; with an empty one it stayed about 5 s (load
average about 30 for all of these).

Server behaviour is unchanged, and no timeout was raised.
