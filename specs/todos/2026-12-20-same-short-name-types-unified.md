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

**Still open in codegen:** `Csv.CsvRow` has a declared niche layout
(`Kind.declared_layout_types`) that `csv_next_row` builds. A user type named `CsvRow` forces
the whole group Boxed, so a compiled `Csv` reader segfaults; no tag fix helps. Fixing it needs
the user type to keep a qualified TIR identity (as `Lower_types.shadows_builtin_adt` does for
a user `Option`), so a bare `CsvRow` always means the stdlib one. That is the same identity
change as the typechecking part below.

## Typechecking part: measured, not started (2026-12-21)

Narrower than the todo says. `Typecheck_nominal` (2026-11) already gives a USER variant an
identity of its own when its short name is declared twice in the program or by the stdlib
(`fn f(e : File.FileError)` called with a user `Mine.Boom` is a type mismatch today), and
maps every identity back to the bare name for the backends (`Typecheck_nominal.bare`,
`Lower_types.convert_ty`), so TIR, mangling, the CAS and the IR oracle never see it. What
still unifies is two STDLIB variants with one short name: `Typecheck_nominal.compute` skips
stdlib declarations ("they reach a check through the cached stdlib env, whose signatures are
bare"), and `typecheck.ml`'s seed walk keys the cached env's types by bare `ci_type`. The
todo's program is that case (`Actor.CallError` beside `RemoteCall.CallError`).

Blast radius today: 8 short names, 23 stdlib variants (`test/test_ctor_tags.ml`
`known_stdlib_variant_collisions`, now a test that fails when the stdlib adds a pair): `Error`
(Compress, Config), `Event` (Js.Dom, JsonStream, SwimDriver), `HEntry` (Hamt, HashMap, Map),
`Level` (Compress.Brotli/Gzip/Zstd, Logger), `Seq` (File, Seq; also a builtin type name),
`T` (CRDT x4), `TransportError` (HttpClient, HttpTransport), `Value` (Config, DataFrame,
Msgpack).

Proposed design: run the nominal pass over the stdlib's own declarations when the stdlib env
is built, so a colliding stdlib variant's identity is `Module.Short` in the cached env (its
ctor_infos' `ci_type`, its signatures), and stop the seed walk from treating such a type's
bare name as the base. Backends unchanged (identities still map back to bare). Places to
touch: `Typecheck_nominal.compute` (stdlib declarations counted), `typecheck.ml`'s seed
`base` (14866), the stdlib env cache and its key (the env's shape changes), the 117 `ci_type`
uses in 11 files (most compare a type name to a ctor's type; they must compare identities),
exhaustiveness, refinecheck's 5 `Typecheck_nominal` users, and error text (an identity prints
short unless a message must tell two apart; `test/errors` goldens may move where a stdlib
type is named).

Risks: (1) the stdlib relies on the unification: `HttpClient` wraps `HttpTransport.request`'s
errors as its own `TransportError` (`HttpTransportError(e)`, stdlib/http_client.march 663,
721, 772, 842, 951). Keeping them apart is a breaking stdlib API change (merge them into one
type, which moves `HttpClient.ConnTimeout` &c.), so it needs the owner. Other pairs may rely
on it the same way; each must be checked. (2) `Seq` is both a builtin type and two stdlib
declarations. (3) The cached stdlib env and LSP hover change shape. Not started: it is a
breaking change plus a multi-file refactor of the type-identity code.

No warning shipped either: the cases a warning could name (a user type named like a stdlib
type, or two user modules sharing a name) are already kept apart by the checker, so it would
warn about correct programs. The stdlib-internal case is guarded by the new test instead.
