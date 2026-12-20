# `[P3]` `use Compress.Gzip` and `use CRDT.GCounter` fail with "Module not found" (2026-12-19)

Found in review of PR #1581 (`use Yaml.*` / `use Toml.*`).

`use Compress.Gzip` and `use CRDT.GCounter` fail with "Module `Compress.Gzip` not found (looked
for `compress/gzip.march`)". The submodule is nested inside a stdlib file, so it is not a
top-level declaration and `Resolver.is_stdlib_module` rejects it. The qualified call
`CRDT.GCounter.increment(...)` works without the `use`, so the resolver is the only thing
rejecting the import.

Affected: `Compress.{Gzip,Deflate,Zstd,Brotli}`, `CRDT.{GCounter,PNCounter,LWWRegister,ORSet}`,
and the `Example*` doc modules in `global_pid`/`msgpack`/`net_frame`/`random`.

Fix: in `Resolver.load_refs`, treat a dotted path whose longest stdlib prefix is a stdlib module
as stdlib-served when no user file matches any candidate. Then confirm that `use M.Sub.*`
typechecks and runs, interpreted and compiled.
