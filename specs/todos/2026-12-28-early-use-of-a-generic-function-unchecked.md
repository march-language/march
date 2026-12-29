# `[P1]` A use checked before a generic function's definition is not compared with it

Two programs that typecheck and should not:

```march
mod T do
  needs IO.Console
  fn b(r, k) do if k == 0 do r + 1 else a(r, k - 1) end end
  fn a(r, k) do if k == 0 do r else b(r, k - 1) end end
  fn main() needs IO.Console do println(to_string(a("s", 3))) end
end
```

The interpreter stops with "builtin +: expected two numbers of the same type".
Compiled code adds 1 to the string's address and prints it.

```march
actor Box do
  state { n : Int }
  init { n: 0 }
  on Bump() do
    let p = h(state.n)
    { n: String.byte_size(p.item) }     -- `p.item` is an Int
  end
end
fn h(x) do { item: x } end
```

The actor crashes with "string_byte_length: expected string". With `h` written
above the actor, the mistake is a type error.

**Cause.** Pass 1 binds every function to one placeholder variable, and a use
that comes before the definition (an actor's handler, one member of a recursive
group) unifies with it. At the end of `check_fn` (`lib/typecheck/typecheck.ml`)
the placeholder is unified with the inferred type only when that type is
`Mono`, or, since 2026-12-28, when it needs a field of a record (`CField`). For
any other generic function the early uses are never compared with the
definition. In the first program `a` is also generalized before `b` is known.

**Fix idea.** Unify the placeholder with one instance of every scheme, as
`close_dep_group` does for modules: the early uses already share one type. That
is the actor case. A recursive group also has to be generalized together, after
its last member, not member by member. Both can refuse programs accepted today,
so run `scripts/oracle-base.sh types` and the stdlib before landing it.
