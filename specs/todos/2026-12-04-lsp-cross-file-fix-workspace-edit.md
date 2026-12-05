# LSP: offer a fix whose edits are in another file

A compiler fix may now edit another file than its diagnostic's (the `capture_into_pure` fix
giving a callee in another module `needs c`; edits carry `"file"`). The LSP quick-fix
adapter (`lsp/lib/code_actions_diag.ml`) builds its edit against the diagnostic's own
document, so `lsp/lib/analysis.ml` `local_fix` leaves such a fix out of the diagnostic's
`data`. Offer it as a code action with a WorkspaceEdit spanning both documents instead.
