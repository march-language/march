# Two types with the same short name are one type

`[P2]` Two types declared in different modules with the same short name are unified by the
typechecker, and their compiled constructor tags depend on the build's type order. Any
program can hit it: a user type named like a stdlib type is enough.

Found while adding `Actor.CallError` beside the existing `RemoteCall.CallError`
(`specs/progress/2026-12-18-call-error-type.md`; the actor type was renamed
`CallFailure` to avoid it).

**Typechecking.** A module-declared type's bare name is its canonical identity (the
`FileError` comment in `lib/typecheck/typecheck_builtins.ml`, `Typecheck_unify.surface_ty`'s
`TyCon` arm), so the two types are the same `TCon`. With a second `type CallError =
Timeout | Abandoned(String) | ActorDied | NotAlive | NotFound` in `mod Actor`:

```march
mod Main do
  needs IO.Console
  fn f(e : RemoteCall.CallError) : String do
    match e do
      RemoteCall.NoConnection -> "noconn"
      _ -> "other"
    end
  end
  fn main() needs IO.Console do
    println(f(Actor.ActorDied))   -- accepted; prints "other"
  end
end
```

`march --check` reports nothing.

**Codegen.** A type whose short name another type shares is colliding
(`lib/tir/collision_set.ml`): forced Boxed, and its constructors get global tags from a
counter in `0x02000000..` (`variant_ctor_tags` in `lib/tir/llvm_toplevel.ml`), which
depends on which types are in the build and in what order. A value the C runtime builds
with fixed tags (as it builds `FileError`, and as it would have built the actor type) is
then matched against the wrong tag: compiled code compared `0x02000035` with the
runtime's `1` and crashed (SIGSEGV) on the first `Actor.call` error.

Done when the checker keeps the two types apart (the program above is a type error) and
a runtime-built stdlib type's tags cannot be moved by an unrelated type sharing its
short name (or a test fails when a stdlib type the runtime builds becomes colliding).

## Codegen part shipped (2026-12-21)

Runtime-built stdlib variants now keep their declaration-index tags when another type shares
their short name: `Collision_set.runtime_built_types` lists them by TIR name and
`Llvm_toplevel.variant_ctor_tags` skips the collision counter for them (TIR verifier check 4c
accepts that: the other group members still take collision-range tags, which never overlap
the declaration-index range). The repr is unchanged: the group stays forced Boxed, which is
the layout the runtime already builds for every listed type.

`test/test_ctor_tags.ml` (suite `ctor_tags_runtime_built`, run_codegen) derives the
runtime-facing stdlib variants (every stdlib type a builtin's signature names, every name
`runtime/*.c` registers a type id for, and their constructor fields' types, transitively) and
fails when one is neither listed nor in its `not_tag_pinned` exceptions, when a listed type
is not naturally Boxed, when two listed types share a short name, when a listed type shares
its short name with another stdlib type, or when its tags move beside a same-short-name type.
The compiled repro is `adversarial-regressions` "runtime-built FileError/CsvError keep their
tags ..." in run_stdlib.

**Codegen case split out:** a user type named `CsvRow` beside `Csv.CsvRow` (declared niche
layout, built by `csv_next_row`) still forces the group Boxed; no tag fix helps. Filed as
`specs/todos/2026-12-21-user-csvrow-breaks-csv-layout.md`.

## Typechecking part shipped (2026-12-21)

`Typecheck_nominal` (2026-11) already gave a USER variant its own identity when its short name
was declared twice in the program or by the stdlib. What still unified was two STDLIB variants
with one short name: `compute` skipped stdlib declarations and the seed walk keyed the cached
env's types by bare `ci_type`. The todo's program is that case. (`Actor.CallError` was renamed
`CallFailure` before this landed, so the regression uses `Config.Error` vs `Compress.Error`.)

Now:
- `Typecheck_nominal.compute ~stdlib_identities` counts stdlib variant declarations. A short
  name declared at two or more stdlib paths is colliding, and each declaration's identity is
  `Module.Short`. The cold path (stdlib checked alone as `StdlibBaseline`) gets this from the
  declarations; the warm path gets it from the cached env's dotted `ci_type`s
  (`Typecheck.stdlib_identities_of_ctors`), so both resolve the same way.
- Stdlib-span references resolve only to stdlib declarations.
- A bare use of a stdlib-colliding name (`Error`, `Event`, `HEntry`, `Level`, `T`, `Value`)
  that no enclosing declaration or `use` import pins down is the new error `ambiguous_type`
  (`Typecheck_unify.surface_ty`), naming every candidate. Explain page:
  `specs/lang/errors/ambiguous_type.md`.
- Backends unchanged: identities still map back to bare names.
- Cache key: both stdlib env caches (`bin/main.ml` `get_stdlib_tc_env`, `lib/repl/repl.ml`)
  are keyed on the compiler build id, so an env cached by an older compiler is never read.

Two of the eight groups relied on unification and changed (breaking, owner-approved):
`HttpClient.TransportError` is gone (HttpClient wraps `HttpTransport.TransportError`), and
`File.Seq` is gone (File's streaming readers build a `Seq.Seq` with `Seq.unfold`; `Seq.Seq` is
a private `ptype`, which the browser compiler enforces). The other six keep their names.

Tests: `test/errors/type_mismatch_66` (the todo's program, "expected `Config.Error` but got
`Compress.Error`"), `test/errors/ambiguous_type_1`; `test_stdlib_has_no_type_errors`
(run_compiler `error_improvements`) now reads stdlib-baseline errors through
`MARCH_DEBUG_STDLIB_ERRORS=1` and fails on any (before, an error injected into the stdlib
passed it); `known_stdlib_variant_collisions` in `test/test_ctor_tags.ml` lists the six
remaining groups.
