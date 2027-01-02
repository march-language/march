# An `extern` called in its own module ran another module's function

2027-01-01. Compiled only. Found when `frontlib.march` declared `extern ... fn start()` and
its call went to `MarchFilter.start`, which `MarchParse` imports.

Lowering resolves a bare name through the module's own functions, its imports, the
enclosing modules, and last a program-wide table of every module's imports. An extern was in
none of the first three, so another module's `import` won. `Lower_state.note_externs` now
records externs by module, and `resolve_alias` stops at one in scope before the
program-wide table.

Test: `test_extern_not_hijacked_by_another_import` (`test/test_codegen.ml`).
