# `Gpu.element_count` and `Gpu.check_dispatch` missing from the stdlib reference

**Done 2026-12-17.**

The "Regenerate Stdlib Docs" workflow failed on every main commit from
2026-12-15 on: doc-lint Check D found no anchor for `Gpu.element_count` and
`Gpu.check_dispatch` on the generated `Gpu.html`, so the published stdlib
reference stopped updating.

Cause: `stdlib/gpu.march` wrote four docs on one line as `doc """text"""`.
The march_doc generator (`lib/march_doc/parser.march`, the `doc """` branch of
`parse_entries_go` and of the indent scan) treats a line starting with
`doc """` as the start of a multi-line block and reads until the next line
containing `"""`. That line is the NEXT one-line doc, so the declaration in
between was swallowed: `element_count` (up to `same_extent`'s doc) and
`check_dispatch` (up to `check_readback`'s doc).

Fix here: those four docs use the one-line `doc "text"` form, as 54 other
stdlib files do. The generator should also accept `doc """text"""` on one
line; that fix belongs in the march_doc repository.
