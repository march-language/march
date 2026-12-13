# `--jit`: a user function named `show` segfaults

Found 2026-11-26 while writing `test/cap_conformance/restrict_actor_kinds.march`.

A module-level function named `show` (the name of the `Show` interface
method) crashes the ORC JIT at run time. The interpreter and a compiled
binary run the same program correctly; renaming the function (`verdict`)
fixes the JIT run.

```march
mod J do
  needs IO.Console
  fn show(r : Result(a, String)) : String do
    match r do
    Ok(_) -> "allowed"
    Err(e) -> e
    end
  end
  fn main() do
    println(show(Ok(())))
  end
end
```

`march --jit j.march` →
`march: fatal SIGSEGV si_code=2 addr=0x9 ... fault outside its stack`, exit 139.
`march j.march` and `march --compile` print `allowed`.

Likely the same family as a module-level fn named like a builtin (the
typechecker and the runtime resolve the name differently): the JIT seems to
dispatch `show(...)` to the interface method / a builtin while the program's
own `show` was typechecked. Fix: make the JIT resolve the user function
first, as the interpreter and the compiled path do, and add a `test_jit` case.

## Fixed (2026-12-13)

Not a JIT dispatch bug, but a lowering difference. The native build lowers with
`shadow_builtins:true`, which renames an entry-module fn whose name is an interface method
(`show`, `eq`, `compare`, `hash`, or any declared method) or a builtin (`not`). `--jit` lowered
the whole program the way it lowers a REPL fragment, with `shadow_builtins:false`. So the
user's `show` kept the method's TIR name, and mono's name-collision check compared the
parameter type `Result(a, String)` with the argument type `Result((), String)`. The two
mangle differently, so mono sent the user's own call to the `Show` impl for `Result`:
SIGSEGV on both JIT backends. A generic `fn show(x)` printed `1` instead of the user's
result.

`Repl_jit.lower_module` takes `?shadow_builtins` (default `false`, for REPL fragments, which
bind fns by bare name). `run_program`, the whole-program `--jit` path, passes `true`, as the
native build does.

Test: `test/test_jit.ml`, "march --jit runs a user fn named like an interface method" (ORC and
clang). It also checks that the stdlib's own `show` (a list of `Result`s) and `not` calls
still reach the interface impl and the builtin.
