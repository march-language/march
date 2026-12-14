`[P3]` Native REPL: a function with a nested local `fn` declared at the prompt fails with "jit error: hd" (2026-11-11)

Declaring at the REPL prompt a function whose body defines a local helper `fn go(...)` prints
`jit error: hd` (an uncaught `List.hd` failure) and the function is not defined. A plain function
declared the same way works. The same function in a file runs interpreted and compiled (it is the
shape of `list_len_pr` in stdlib/presence.march).

Repro (`printf '...' | march repl`):

```march
fn len2(xs) do
  fn go(ys, acc) do
    match ys do
      Nil -> acc
      Cons(_, t) -> go(t, acc + 1)
    end
  end
  go(xs, 0)
end
len2([1, 2, 3])
```

Expected: `val len2 = <fn>` then `= 3`.
Actual (REPL): `jit error: hd`, then "I cannot find `len2`".

Source: declaration fragments in lib/jit/repl_jit.ml. Found while re-verifying the 2026-10-18 doc
sweep claims on 2026-11-11, a7110f95f.

Update 2026-11-17 (ocap p4 Task 7): the message is now `jit error: no compiled body for `len2``.
A polymorphic fn declared at the prompt hits the same path (no instantiated body); before the
fix, on the ocap p4 branch, `run_decl` bound a lifted Authority-policy lambda to the name and the
first call crashed (SIGSEGV).

## Fixed (verified 2026-12-13)

Already fixed on main by 015208f ("JIT runs prompt use imports and generic fns",
specs/progress/2026-12-12-repl-jit-prompt-use-and-generic-fns.md): the unannotated `len2` is
generic, and a generic fn declared at the prompt now keeps its declaration and is compiled at
the types each later line uses. The repro prints `val len2 = <fn>` then `= 3`; an annotated
`len3(xs : List(Int)) : Int` with the same local `go` works too.

This commit adds the missing regression test: `test/test_jit.ml` "a prompt fn with a local fn
(JIT)". It passes; it was not run against a compiler from before 015208f.
