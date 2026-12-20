# `[P3]` `use Compress.Gzip` and `use CRDT.GCounter` fail with "Module not found" (2026-12-19)

**Fixed (2026-12-20).** Three layers each refused it:
- Resolver (`lib/resolver/resolver.ml`, `load_refs`): when no user file serves any candidate
  and the whole path is no top-level stdlib module, the longest strict prefix that is a stdlib
  module (and is not user-provided) now serves the import if its file really nests the rest
  (`stdlib_declares_nested`: parses that stdlib file once per process and walks its nested
  `mod`s; memoised). `use Compress.Nope` and `use CRDT.GCounter.Deeper` still report "not
  found". Precedence is unchanged: user-file candidates are tried first, and a user-provided
  prefix (`compress.march` with `mod Compress do mod Gzip`) is not the stdlib's, so its file
  loads as before. The legacy-name rule (`2026-12-19-legacy-stdlib-name-user-module-never-preferred`)
  is untouched.
- Lowering (`lib/tir/lower.ml`): a dotted `use A.B` (no selector) registered nothing, so a
  compiled `B.f()` was "not a function in scope" while the typechecker (its `UseSingle`
  re-export) accepted it. Both `DUse` handlers (entry and nested module) now register the
  lexical prefix mapping `alias A.B as B` registers. This also fixes `use A.B` + `B.f()` for a
  user `mod A do mod B` in another file, compiled.
- Interpreter (`lib/eval/eval.ml`): a dotted `use A.B` was a no-op there too; a top-level
  `mod Foo.Bar` in its own file then failed `Bar.hi()` with "unbound variable" (the stdlib
  nested case happened to resolve through the module registry). It now evaluates as
  `alias A.B as B`.

`use M.Sub.*` needed only the resolver change.

Tests: `test/imports/use_nested_stdlib_submodule.march` (`use CRDT.GCounter`,
`use CRDT.PNCounter.*`, `use Compress.Gzip.*`) and `test/imports/user_nested_submodule_shadow/`
(a user `compress/gzip.march` declaring `mod Compress.Gzip` wins under both `use` forms), run
interpreted and compiled against their `.expected` by `test/dune`. Not on the JS target: gzip
has no JS helper.

Not fixed: `use A.B` of a module nested in the ENTRY file itself (`mod U do mod A do mod B`,
then `use A.B` in `U`) is still "Module `A.B` not found" from the resolver; the resolver only
looks at files.

---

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
