# `[P3]` A `let` with a pattern at the native REPL does not see earlier names

```
march(1)> let k = { p: 3, q: 4 }
march(2)> let { p: z } = k
runtime error: unbound variable: k
```

`lib/repl/repl.ml` compiles a `let` with a plain name (`Repl_jit.run_decl`) and
hands any other pattern to the interpreter, whose environment does not hold the
names the JIT bound. `MARCH_REPL_INTERP=1` works.
