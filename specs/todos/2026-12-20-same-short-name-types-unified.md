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
